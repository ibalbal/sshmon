import AppKit
import Foundation
import Observation
import os
import SSHMonTestSupport
@testable import SSHMonCore
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

// MARK: - Test Doubles (Zero Dependency on 05C-A / 05C-D)

@MainActor
@Observable
final class TestInMemoryClipboard: TerminalClipboard {
    private var storage: [NSPasteboard.PasteboardType: String] = [:]
    private(set) var writeCount = 0

    init(string: String? = nil) {
        if let string {
            storage[.string] = string
        }
    }

    @discardableResult
    func clearContents() -> Int {
        storage.removeAll()
        return writeCount
    }

    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        storage[dataType] = string
        writeCount += 1
        return true
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        storage[dataType]
    }
}

@MainActor
final class StubMacTerminalSurfaceHost: NSView, MacTerminalSurfaceHosting {
    var hostedSurfaceView: NSView? { self }
    var renderSurface: TerminalRenderSurface?
    var hostedRenderSurface: TerminalRenderSurface? { renderSurface }
    private(set) var isSurfaceBound = false
    var latestPresentedSnapshot: TerminalPresentedSnapshot?
    weak var eventDelegate: (any MacTerminalViewEventDelegate)?

    private(set) var boundSourceIDs: [UInt64] = []
    private(set) var unbindCount = 0
    private(set) var imeHistory: [TerminalIMEComposition?] = []
    private(set) var interactionHistory: [MacTerminalInteractionChange] = []
    private(set) var subrowOffsets: [Double] = []
    private(set) var panOffsets: [TerminalPoint] = []
    private(set) var viewportScalePolicies: [TerminalViewportScalePolicy] = []
    private(set) var appliedLayouts: [TerminalLayoutPresentation] = []
    private(set) var appearanceUpdates: [(TerminalAppearancePresentation, TerminalAccessibilityPreferences)] = []
    private(set) var policyUpdates: [TerminalSurfacePolicyState] = []
    private(set) var searchSummaries: [TerminalSearchSummary] = []
    private(set) var findBarVisibilityHistory: [Bool] = []

    var latestIMEComposition: TerminalIMEComposition? {
        imeHistory.last ?? nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func bind(source: TerminalRenderSource, clearColor: TerminalLinearColor) {
        isSurfaceBound = true
        boundSourceIDs.append(source.sourceID)
    }

    func unbind() {
        isSurfaceBound = false
        unbindCount += 1
        latestPresentedSnapshot = nil
    }

    func setFindBarVisible(_ visible: Bool) {
        findBarVisibilityHistory.append(visible)
    }

    func updateIMEComposition(_ composition: TerminalIMEComposition?) {
        imeHistory.append(composition)
    }

    func updateInteraction(_ change: MacTerminalInteractionChange) {
        interactionHistory.append(change)
    }

    func updateSubrowOffset(_ subrowOffset: Double) {
        subrowOffsets.append(subrowOffset)
    }

    private(set) var requestedPanOffset: TerminalPoint = .zero

    func updateViewportPanOffset(_ panOffset: TerminalPoint) {
        let maxPan = latestPresentedSnapshot?.layout.viewportTransform.maxPanOffset ?? .zero
        let clamped = TerminalPoint(
            x: min(maxPan.x, max(0.0, panOffset.x.isFinite ? panOffset.x : 0.0)),
            y: min(maxPan.y, max(0.0, panOffset.y.isFinite ? panOffset.y : 0.0))
        )
        requestedPanOffset = clamped
        panOffsets.append(clamped)
    }

    @discardableResult
    func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
        let transform = latestPresentedSnapshot?.layout.viewportTransform ?? .identity
        let cur = requestedPanOffset
        let safeDX = deltaX.isFinite ? deltaX : 0.0
        let safeDY = deltaY.isFinite ? deltaY : 0.0
        let targetX = transform.canPanHorizontally ? min(transform.maxPanOffset.x, max(0.0, cur.x + safeDX)) : cur.x
        let targetY = transform.canPanVertically ? min(transform.maxPanOffset.y, max(0.0, cur.y + safeDY)) : cur.y
        let consumed = TerminalPoint(x: targetX - cur.x, y: targetY - cur.y)
        if abs(consumed.x) > 1e-4 || abs(consumed.y) > 1e-4 {
            updateViewportPanOffset(TerminalPoint(x: targetX, y: targetY))
        }
        return consumed
    }

    func updateViewportScalePolicy(_ policy: TerminalViewportScalePolicy) {
        viewportScalePolicies.append(policy)
    }

    func applyLayout(_ layout: TerminalLayoutPresentation) {
        appliedLayouts.append(layout)
    }

    func updateDisplayAppearance(
        _ appearance: TerminalAppearancePresentation,
        accessibility: TerminalAccessibilityPreferences
    ) {
        appearanceUpdates.append((appearance, accessibility))
    }

    func updateSurfacePolicy(_ policy: TerminalSurfacePolicyState) {
        policyUpdates.append(policy)
    }

    func updateSearchSummary(_ summary: TerminalSearchSummary) {
        searchSummaries.append(summary)
    }
}

@MainActor
@Observable
final class RecordingMacTerminalSessionDriver: MacTerminalSessionDriver {
    let id: UUID
    var state: TerminalSessionState
    let renderSource: TerminalRenderSource
    var isRequestingControl: Bool = false
    var writeTarget: TerminalWriteTarget?
    var currentAttachmentIdentity: TerminalAttachmentIdentity?
    var lastCloseOutcome: TerminalCloseOutcome?

    private(set) var sentInputs: [TerminalInput] = []
    private(set) var pastedTexts: [String] = []
    private(set) var scrollRequests: [TerminalScrollRequest] = []
    private(set) var anchoredSelections: [TerminalAnchoredSelectionRequest] = []
    private(set) var selectionRequests: [TerminalSelectionRequest] = []
    private(set) var appliedConfigurations: [TerminalEngineConfiguration] = []
    private(set) var searchQueries: [TerminalSearchQuery?] = []
    private(set) var moveSearchCalls: [(TerminalSearchDirection, UInt64)] = []
    private(set) var deliveredRequests: [(TerminalDeliveryRequest, TerminalWriteTarget)] = []
    private(set) var clearScrollbackCount = 0
    private(set) var resetTerminalModesCount = 0
    private(set) var requestControlCount = 0
    private(set) var reconnectNowCount = 0
    private(set) var detachCount = 0
    private(set) var forgetCalls: [Bool] = []

    var anchoredSelectionHandler: ((TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome)?
    private var selectionIsActive = false
    private var storedSelectedText: String?
    var selectedTextResult: String? {
        get { selectionIsActive ? storedSelectedText : nil }
        set {
            storedSelectedText = newValue
            selectionIsActive = (newValue != nil)
        }
    }
    var screenTextResult: String = ""
    var searchHandler: ((TerminalSearchQuery?) async -> TerminalSearchSummary)?
    var moveSearchHandler: ((TerminalSearchDirection, UInt64) async -> TerminalSearchSummary)?
    var semanticSnapshotResult: TerminalSemanticSnapshot
    var commandOutputHandler: ((UInt64, UInt64, Bool) async throws -> String)?
    var deliverHandler: ((TerminalDeliveryRequest, TerminalWriteTarget) async -> TerminalDeliveryResult)?
    var requestControlResult: TerminalControlRequestResult = .submitted

    init(id: UUID = UUID(), writable: Bool = true) {
        self.id = id
        var initial = TerminalSessionState()
        initial.link = .attached(
            AirTTYTerminalAttachedInfo(
                sessionID: "conn-\(id.uuidString.prefix(8))",
                ptySessionID: "pty-\(id.uuidString.prefix(8))",
                route: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: Date()),
                resumed: false,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: 1,
                replacedSession: false
            )
        )
        initial.controlRole = writable ? .controller : .observer
        initial.controlState = AirTTYPTYControlState(
            role: writable ? .controller : .observer,
            writeMode: "exclusive",
            controllerDeviceName: writable ? "This Mac" : "Other Mac"
        )
        self.state = initial
        self.renderSource = TerminalRenderSource(state: TerminalStateGuard(options: .default))
        self.writeTarget = nil
        self.semanticSnapshotResult = TerminalSemanticSnapshot(
            sessionID: id,
            revision: 0,
            bufferGeneration: 1,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: []
        )
    }

    func send(_ input: TerminalInput) { sentInputs.append(input) }
    func paste(_ text: String) { pastedTexts.append(text) }
    func clearScrollback() { clearScrollbackCount += 1 }
    func resetTerminalModes() { resetTerminalModesCount += 1 }

    func applyConfiguration(_ configuration: TerminalEngineConfiguration) async -> TerminalConfigurationResult {
        appliedConfigurations.append(configuration)
        return .applied
    }

    func scroll(_ request: TerminalScrollRequest) {
        scrollRequests.append(request)
        let bottom = state.scroll.bottomLine
        let current = state.scroll.topLine
        let nextTop: Int
        switch request {
        case .lines(let delta): nextTop = max(0, min(bottom, current + delta))
        case .pages(let delta): nextTop = max(0, min(bottom, current + delta * 24))
        case .toBottom: nextTop = bottom
        case .toLine(let line): nextTop = max(0, min(bottom, line))
        }
        state.scroll = TerminalScrollState(
            topLine: nextTop,
            bottomLine: bottom,
            isUserScrolling: nextTop < bottom,
            unseenLinesBelow: nextTop < bottom ? state.scroll.unseenLinesBelow : 0,
            scrollbackLimit: state.scroll.scrollbackLimit
        )
    }

    func select(_ request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome {
        anchoredSelections.append(request)
        let outcome: TerminalAnchoredSelectionOutcome
        if let anchoredSelectionHandler {
            outcome = anchoredSelectionHandler(request)
        } else {
            outcome = .applied(
                TerminalSelectionRange(
                    startRow: request.startHistoryRow - request.historyTrimBaseline,
                    startCol: request.startCol,
                    endRow: request.endHistoryRow - request.endHistoryTrimBaseline,
                    endCol: request.endCol
                )
            )
        }
        if case .applied = outcome {
            selectionIsActive = true
        }
        return outcome
    }

    func select(_ request: TerminalSelectionRequest) {
        selectionRequests.append(request)
        switch request {
        case .clear:
            selectionIsActive = false
        case .range, .word, .line, .all:
            selectionIsActive = true
        }
    }

    func selectedText() async -> String? { selectedTextResult }
    func screenText(range: TerminalTextRange) async -> String { screenTextResult }

    func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        searchQueries.append(query)
        if let searchHandler {
            return await searchHandler(query)
        }
        let gen = UInt64(searchQueries.count)
        guard let query, !query.text.isEmpty else {
            return TerminalSearchSummary(generation: gen, matchCount: 0, currentIndex: nil, truncated: false, status: .cleared)
        }
        return TerminalSearchSummary(generation: gen, matchCount: 3, currentIndex: 0, truncated: false, status: .ready)
    }

    func moveSearch(_ direction: TerminalSearchDirection, generation: UInt64) async -> TerminalSearchSummary {
        moveSearchCalls.append((direction, generation))
        if let moveSearchHandler {
            return await moveSearchHandler(direction, generation)
        }
        return TerminalSearchSummary(generation: generation, matchCount: 3, currentIndex: direction == .next ? 1 : 2, truncated: false, status: .ready)
    }

    func semanticSnapshot() async -> TerminalSemanticSnapshot { semanticSnapshotResult }

    func commandOutput(blockID: UInt64, revision: UInt64, includeCommand: Bool) async throws -> String {
        if let commandOutputHandler {
            return try await commandOutputHandler(blockID, revision, includeCommand)
        }
        throw TerminalSemanticReadError.notFound
    }

    func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
        deliveredRequests.append((request, target))
        if let deliverHandler {
            return await deliverHandler(request, target)
        }
        guard target.sessionID == id else { return .rejected(.wrongSession) }
        guard state.canWrite else { return .rejected(.notWritable) }
        switch request {
        case .paste(let text, let requireBracketed):
            if requireBracketed && text.contains(where: \.isNewline) && !state.modes.bracketedPasteMode {
                return .rejected(.bracketedPasteRequired)
            }
            return .written(bytes: text.utf8.count)
        case .text(let text):
            return .written(bytes: text.utf8.count)
        case .bytes(let data):
            return .written(bytes: data.count)
        }
    }

    func requestControl() async -> TerminalControlRequestResult {
        requestControlCount += 1
        return requestControlResult
    }

    func reconnectNow() { reconnectNowCount += 1 }
    func attachIfDeferred() async -> AirTTYTerminalStartResult { .started }
    func detach() async { detachCount += 1 }
    @discardableResult
    func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
        _ = expected
        return .confirmedHostExit(exitCode: 0)
    }
    @discardableResult
    func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        switch mode {
        case .historyOnly: forgetCalls.append(false)
        case .terminating: forgetCalls.append(true)
        }
        return .forgotten
    }
    func saveCheckpoint() async {}
    func clearInputNotice() { state.inputNotice = nil }
    func clearRestoreGap() { state.restoreGap = false }
    func clearShellReplacedNotice() { state.shellReplacedNotice = false }
}
