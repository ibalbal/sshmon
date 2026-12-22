import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

// Compile-time proof that `MacTerminalSessionDriver` is strictly a subset of `TerminalSessionCore`'s
// existing public API, so `05C-D` needs zero forwarding wrapper class.
extension TerminalSessionCore: @retroactive MacTerminalSessionDriver {}

@MainActor
final class MacTerminalHostContractsTests: XCTestCase {
    func testHostContractProtocolsAndCoreSubsetConformance() async throws {
        let renderThread = TerminalWindowRenderThread(name: "test.window.render")
        defer { renderThread.invalidate() }

        let windowProvider = StubMacWindowRenderThreadProvider(renderThread: renderThread)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.delegate = windowProvider
        XCTAssertTrue(window.macWindowRenderThreadProvider === windowProvider)
        XCTAssertTrue(windowProvider.windowRenderThread === renderThread)
        XCTAssertEqual(windowProvider.displayMaxRefreshRateHz, 120)

        let dummyView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        windowProvider.refreshDisplayCadence(for: dummyView)
        XCTAssertEqual(windowProvider.cadenceRefreshCount, 1)

        let layoutMetrics = StubMacTerminalLayoutMetrics()
        let presentationBuilder = StubMacTerminalPresentationBuilder()
        let store = makeTestAppearanceStore()
        let appearanceInput = MacTerminalAppearanceInput(
            store: store,
            temporaryFontSizeDelta: 1,
            isDarkAppearance: true,
            accessibility: TerminalAccessibilityPreferences(increasedContrast: true)
        )
        XCTAssertEqual(appearanceInput.effectiveFontSize, min(22, max(10, store.fontSize + 1)))
        XCTAssertEqual(
            MacTerminalAppearanceInput(store: store, temporaryFontSizeDelta: -100, isDarkAppearance: false).effectiveFontSize,
            MacTerminalAppearanceInput.minMacFontSize
        )
        XCTAssertEqual(
            MacTerminalAppearanceInput(store: store, temporaryFontSizeDelta: 100, isDarkAppearance: true).effectiveFontSize,
            MacTerminalAppearanceInput.maxMacFontSize
        )

        let font = presentationBuilder.fontDescription(for: appearanceInput)
        let metrics = layoutMetrics.cellMetrics(for: font, backingScale: 2.0)
        let layout = layoutMetrics.layoutSnapshot(
            revision: 1,
            boundsSize: CGSize(width: 800, height: 480),
            backingScale: 2.0,
            font: font,
            contentInsets: TerminalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8),
            subrowOffset: 0
        )
        XCTAssertGreaterThanOrEqual(layout.columns, 2)
        XCTAssertGreaterThanOrEqual(layout.rows, 1)
        XCTAssertEqual(layout.cellMetrics, metrics)

        let engineConfig = presentationBuilder.engineConfiguration(revision: 1, layout: layout, input: appearanceInput)
        XCTAssertEqual(engineConfig.palette.ansi16.count, 16)
        XCTAssertEqual(engineConfig.layout, layout)

        let appearancePresentation = presentationBuilder.appearancePresentation(revision: 2, input: appearanceInput)
        XCTAssertEqual(appearancePresentation.appearanceRevision, 2)
        XCTAssertTrue(appearancePresentation.isDarkAppearance)

        let presentation = presentationBuilder.presentationState(
            revisions: MacTerminalPresentationRevisions(
                layoutRevision: 1,
                appearanceRevision: 2,
                interactionRevision: 3,
                transformRevision: 4
            ),
            layout: layout,
            input: appearanceInput,
            interaction: TerminalInteractionPresentation(interactionRevision: 3, isFocused: true),
            transform: TerminalTransformPresentation(
                transformRevision: 4,
                drawableSize: layout.drawableSize,
                subrowOffset: 0,
                contentInsets: layout.contentInsets
            )
        )
        XCTAssertEqual(presentation.layout.layoutRevision, 1)
        XCTAssertEqual(presentation.appearance.appearanceRevision, 2)
        XCTAssertEqual(presentation.interaction.interactionRevision, 3)
        XCTAssertEqual(presentation.transform.transformRevision, 4)
        XCTAssertEqual(presentationBuilder.clearColor(for: appearanceInput).a, 1.0)

        // Presentation updates live on SwiftTerm's `MacTerminalPresentationSink` (05C-A), not the session driver.
        let sink = StubMacTerminalPresentationSink()
        let presentationSink: any MacTerminalPresentationSink = sink
        presentationSink.updateIMEComposition(TerminalIMEComposition(text: "你好"))
        presentationSink.updateIMEComposition(nil)
        presentationSink.updateInteraction(.focus(true, at: .now))
        presentationSink.updateSubrowOffset(4.5)
        presentationSink.applyLayout(presentation.layout)
        presentationSink.updateDisplayAppearance(
            appearancePresentation,
            accessibility: TerminalAccessibilityPreferences(reduceMotion: true)
        )
        presentationSink.updateSurfacePolicy(.default)

        let coreSearch = TerminalSearchSummary(
            generation: 5,
            matchCount: 9,
            currentIndex: 1,
            truncated: false,
            status: .ready
        )
        let viewSearch = MacTerminalSearchSummary(coreSearch)
        XCTAssertEqual(viewSearch, MacTerminalSearchSummary(generation: 5, matchCount: 9, currentIndex: 1, truncated: false, status: .ready))
        presentationSink.updateSearchSummary(viewSearch)
        XCTAssertEqual(
            sink.recordedEvents,
            ["ime", "ime", "interaction", "subrow", "layout", "appearance", "policy", "searchSummary"]
        )

        XCTAssertEqual(
            TerminalSearchQuery(MacTerminalSearchQuery(text: "err", caseSensitive: true, isRegex: true)),
            TerminalSearchQuery(text: "err", caseSensitive: true, isRegex: true)
        )
        XCTAssertEqual(TerminalSearchDirection(TerminalSearchStep.previous), .previous)
        XCTAssertEqual(TerminalSearchDirection(TerminalSearchStep.next), .next)

        // Exercise a REAL `TerminalSessionCore` directly as `any MacTerminalSessionDriver`.
        let core = try await makeAttachedDemoCoreForWriteTarget()
        defer { Task { await core.detach() } }
        let realDriver: any MacTerminalSessionDriver = core
        XCTAssertEqual(realDriver.id, core.id)
        XCTAssertEqual(realDriver.state, core.state)
        XCTAssertEqual(realDriver.renderSource.sourceID, core.renderSource.sourceID)
        XCTAssertFalse(realDriver.isRequestingControl)
        let target = try XCTUnwrap(realDriver.writeTarget)
        let attachmentIdentity = try XCTUnwrap(realDriver.currentAttachmentIdentity)
        XCTAssertEqual(attachmentIdentity, target.identity)
        XCTAssertNil(realDriver.lastCloseOutcome)

        let configOutcome = await realDriver.applyConfiguration(engineConfig)
        XCTAssertEqual(configOutcome, .applied)
        realDriver.send(.focus(true))
        realDriver.send(.focus(false))
        realDriver.clearInputNotice()

        // Also verify `MacTerminalSessionDriver` can be substituted by a lightweight test double.
        let driver = StubMacTerminalSessionDriver()
        driver.stubWriteTarget = target
        driver.stubAttachmentIdentity = attachmentIdentity
        XCTAssertEqual(driver.id, driver.stubSessionID)
        XCTAssertEqual(driver.state, TerminalSessionState())
        XCTAssertNotEqual(driver.renderSource.sourceID, 0)
        XCTAssertFalse(driver.isRequestingControl)
        XCTAssertEqual(driver.writeTarget, target)
        XCTAssertEqual(driver.currentAttachmentIdentity, attachmentIdentity)
        XCTAssertNil(driver.lastCloseOutcome)

        driver.send(.text("abc"))
        driver.send(.key(TerminalKeyEvent(key: .unicode(97), text: "a")))
        driver.send(.mouse(TerminalMouseEvent(action: .press, button: .left, col: 2, row: 3)))
        driver.send(.focus(true))
        driver.send(.bytes(Data([0x0C])))
        driver.paste("line1\nline2")
        driver.clearScrollback()
        driver.resetTerminalModes()
        let stubConfigOutcome = await driver.applyConfiguration(engineConfig)
        XCTAssertEqual(stubConfigOutcome, .applied)
        driver.scroll(.toBottom)

        let anchored = TerminalAnchoredSelectionRequest(
            bufferGeneration: 1,
            historyTrimBaseline: 0,
            startHistoryRow: 0,
            startCol: 0,
            endHistoryRow: 0,
            endCol: 4
        )
        XCTAssertEqual(driver.select(anchored), .rejectedBufferChanged)
        driver.select(.clear)
        let selected = await driver.selectedText()
        XCTAssertEqual(selected, "selected")
        let screen = await driver.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 5))
        XCTAssertEqual(screen, "screen")

        let searchResult = await driver.search(TerminalSearchQuery(text: "foo"))
        XCTAssertEqual(searchResult.status, .ready)
        let nextMatch = await driver.moveSearch(.next, generation: searchResult.generation)
        XCTAssertEqual(nextMatch.currentIndex, 0)

        let sem = await driver.semanticSnapshot()
        XCTAssertEqual(sem.sessionID, driver.id)
        let cmdOut = try await driver.commandOutput(blockID: 1, revision: 1, includeCommand: false)
        XCTAssertEqual(cmdOut, "ok")

        let deliveryResult = await driver.deliver(.paste("note", requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(deliveryResult, .written(bytes: 4))

        let controlResult = await driver.requestControl()
        XCTAssertEqual(controlResult, .submitted)
        driver.reconnectNow()
        let attachResult = await driver.attachIfDeferred()
        XCTAssertEqual(attachResult, .started)
        await driver.saveCheckpoint()
        driver.clearInputNotice()
        driver.clearRestoreGap()
        driver.clearShellReplacedNotice()
        await driver.detach()
        let closeOutcome = await driver.close(expecting: attachmentIdentity)
        XCTAssertEqual(closeOutcome, .confirmedHostExit(exitCode: 0))
        let forgetHistoryResult = await driver.forget(.historyOnly)
        XCTAssertEqual(forgetHistoryResult, .forgotten)
        let forgetTerminatingResult = await driver.forget(.terminating(expecting: attachmentIdentity))
        XCTAssertEqual(forgetTerminatingResult, .forgotten)

        XCTAssertEqual(
            driver.recordedActions,
            [
                "send", "send", "send", "send", "send",
                "paste", "clearScrollback", "resetTerminalModes", "applyConfiguration", "scroll",
                "selectAnchored", "select",
                "reconnectNow", "saveCheckpoint",
                "clearInputNotice", "clearRestoreGap", "clearShellReplacedNotice",
                "detach", "close", "forget:historyOnly", "forget:terminating"
            ]
        )
    }

    private func makeAttachedDemoCoreForWriteTarget() async throws -> TerminalSessionCore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-stub-cp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: dir.path) {
                    try FileManager.default.removeItem(at: dir)
                }
            } catch {
                XCTFail("Failed to remove temporary directory: \(error)")
            }
        }
        let core = TerminalSessionCore(
            transport: DemoTerminalPTYTransport(scenario: .custom(initialOutput: "$ ")),
            appearance: makeTestAppearanceStore(),
            checkpoints: TerminalCheckpointStore(directory: dir),
            checkpointing: nil,
            hostingResolver: DemoTerminalHostingResolver(),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()
        try await waitForAirTTYTerminalState("Helper demo core attaches") {
            core.writeTarget != nil
        }
        return core
    }
}

// MARK: - Protocol Conformance Test Doubles

@MainActor
private final class StubMacWindowRenderThreadProvider: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    let windowRenderThread: TerminalWindowRenderThread?
    let displayMaxRefreshRateHz: Int = 120
    var cadenceRefreshCount = 0

    init(renderThread: TerminalWindowRenderThread) { self.windowRenderThread = renderThread }
    func refreshDisplayCadence(for view: NSView) { _ = view; cadenceRefreshCount += 1 }
    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) { _ = surface; completion(.success(nil)) }
}

@MainActor
private final class StubMacTerminalPresentationSink: MacTerminalPresentationSink {
    var recordedEvents: [String] = []

    func updateIMEComposition(_ composition: TerminalIMEComposition?) { _ = composition; recordedEvents.append("ime") }
    func updateInteraction(_ change: MacTerminalInteractionChange) { _ = change; recordedEvents.append("interaction") }
    func updateSubrowOffset(_ subrowOffset: Double) { _ = subrowOffset; recordedEvents.append("subrow") }
    func applyLayout(_ layout: TerminalLayoutPresentation) { _ = layout; recordedEvents.append("layout") }
    func updateDisplayAppearance(_ appearance: TerminalAppearancePresentation, accessibility: TerminalAccessibilityPreferences) {
        _ = (appearance, accessibility); recordedEvents.append("appearance")
    }
    func updateSurfacePolicy(_ policy: TerminalSurfacePolicyState) { _ = policy; recordedEvents.append("policy") }
    func updateSearchSummary(_ summary: MacTerminalSearchSummary) { _ = summary; recordedEvents.append("searchSummary") }
}

@MainActor
private struct StubMacTerminalLayoutMetrics: MacTerminalLayoutMetrics {
    func cellMetrics(for font: TerminalFontDescription, backingScale: Double) -> TerminalCellMetrics {
        TerminalCellMetrics(
            widthPoints: max(6.0, font.pointSize * 0.6),
            heightPoints: max(12.0, font.pointSize * font.lineHeightMultiplier),
            scale: max(1.0, backingScale),
            baselinePoints: 3.0
        )
    }

    func layoutSnapshot(
        revision: UInt64,
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription,
        contentInsets: TerminalEdgeInsets,
        subrowOffset: Double
    ) -> TerminalLayoutSnapshot {
        let safeScale = max(1.0, backingScale)
        let metrics = cellMetrics(for: font, backingScale: safeScale)
        let drawable = TerminalPixelSize(
            width: max(0, Int((boundsSize.width * safeScale).rounded())),
            height: max(0, Int((boundsSize.height * safeScale).rounded()))
        )
        let grid = TerminalLayoutSnapshot.computeGridDimensions(
            drawableSize: drawable,
            scale: safeScale,
            cellMetrics: metrics,
            contentInsets: contentInsets
        )
        return TerminalLayoutSnapshot(
            revision: revision,
            drawableSize: drawable,
            scale: safeScale,
            cellMetrics: metrics,
            columns: max(2, grid.columns),
            rows: max(1, grid.rows),
            contentInsets: contentInsets,
            subrowOffset: subrowOffset
        )
    }
}

@MainActor
private struct StubMacTerminalPresentationBuilder: MacTerminalPresentationBuilder {
    func fontDescription(for input: MacTerminalAppearanceInput) -> TerminalFontDescription {
        TerminalFontDescription(
            familyName: input.fontFamily,
            postScriptName: nil,
            pointSize: input.effectiveFontSize,
            lineHeightMultiplier: input.lineHeightMultiplier
        )
    }

    func enginePalette(for input: MacTerminalAppearanceInput) -> TerminalEnginePalette {
        let fg = input.isDarkAppearance
            ? TerminalFrameColor(red8: 230, green8: 237, blue8: 243)
            : TerminalFrameColor(red8: 28, green8: 36, blue8: 43)
        let bg = input.isDarkAppearance
            ? TerminalFrameColor(red8: 17, green8: 20, blue8: 23)
            : TerminalFrameColor(red8: 248, green8: 249, blue8: 251)
        return TerminalEnginePalette(ansi16: Array(repeating: fg, count: 16), foreground: fg, background: bg, cursor: fg)
    }

    func engineConfiguration(revision: UInt64, layout: TerminalLayoutSnapshot, input: MacTerminalAppearanceInput) -> TerminalEngineConfiguration {
        TerminalEngineConfiguration(
            revision: revision,
            layout: layout,
            palette: enginePalette(for: input),
            scrollbackLines: input.scrollbackLines,
            cursorStyle: input.cursorStyle,
            osc52Policy: input.osc52Policy
        )
    }

    func appearancePresentation(revision: UInt64, input: MacTerminalAppearanceInput) -> TerminalAppearancePresentation {
        let palette = enginePalette(for: input)
        return TerminalAppearancePresentation(
            appearanceRevision: revision,
            defaultForeground: palette.foreground,
            defaultBackground: palette.background,
            isDarkAppearance: input.isDarkAppearance
        )
    }

    func presentationState(
        revisions: MacTerminalPresentationRevisions,
        layout: TerminalLayoutSnapshot,
        input: MacTerminalAppearanceInput,
        interaction: TerminalInteractionPresentation,
        transform: TerminalTransformPresentation
    ) -> TerminalPresentationState {
        TerminalPresentationState(
            layout: TerminalLayoutPresentation(
                layoutRevision: revisions.layoutRevision,
                layout: layout,
                font: fontDescription(for: input),
                ligaturesEnabled: input.ligaturesEnabled
            ),
            appearance: appearancePresentation(revision: revisions.appearanceRevision, input: input),
            interaction: interaction,
            transform: transform,
            accessibility: input.accessibility
        )
    }

    func clearColor(for input: MacTerminalAppearanceInput) -> TerminalLinearColor {
        input.isDarkAppearance ? .black : .white
    }
}

@MainActor
private final class StubMacTerminalSessionDriver: MacTerminalSessionDriver {
    let stubSessionID = UUID()
    private let guardState = TerminalStateGuard(options: .default)
    var stubWriteTarget: TerminalWriteTarget?
    var stubAttachmentIdentity: TerminalAttachmentIdentity?
    var recordedActions: [String] = []

    var id: UUID { stubSessionID }
    var state: TerminalSessionState { TerminalSessionState() }
    var renderSource: TerminalRenderSource { TerminalRenderSource(state: guardState) }
    var isRequestingControl: Bool { false }
    var writeTarget: TerminalWriteTarget? { stubWriteTarget }
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { stubAttachmentIdentity }
    var lastCloseOutcome: TerminalCloseOutcome? { nil }

    func send(_ input: TerminalInput) { _ = input; recordedActions.append("send") }
    func paste(_ text: String) { _ = text; recordedActions.append("paste") }
    func clearScrollback() { recordedActions.append("clearScrollback") }
    func resetTerminalModes() { recordedActions.append("resetTerminalModes") }
    func applyConfiguration(_ configuration: TerminalEngineConfiguration) async -> TerminalConfigurationResult {
        _ = configuration; recordedActions.append("applyConfiguration"); return .applied
    }
    func scroll(_ request: TerminalScrollRequest) { _ = request; recordedActions.append("scroll") }
    func select(_ request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome {
        _ = request; recordedActions.append("selectAnchored"); return .rejectedBufferChanged
    }
    func select(_ request: TerminalSelectionRequest) { _ = request; recordedActions.append("select") }
    func selectedText() async -> String? { "selected" }
    func screenText(range: TerminalTextRange) async -> String { _ = range; return "screen" }
    func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        _ = query; return TerminalSearchSummary(generation: 1, matchCount: 1, currentIndex: 0, truncated: false, status: .ready)
    }
    func moveSearch(_ direction: TerminalSearchDirection, generation: UInt64) async -> TerminalSearchSummary {
        _ = direction; return TerminalSearchSummary(generation: generation, matchCount: 1, currentIndex: 0, truncated: false, status: .ready)
    }
    func semanticSnapshot() async -> TerminalSemanticSnapshot {
        TerminalSemanticSnapshot(sessionID: stubSessionID, revision: 1, bufferGeneration: 1, reflowGeneration: 0, historyTrimBaseline: 0, blocks: [])
    }
    func commandOutput(blockID: UInt64, revision: UInt64, includeCommand: Bool) async throws -> String {
        _ = (blockID, revision, includeCommand); return "ok"
    }
    func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
        _ = (request, target); return .written(bytes: 4)
    }
    func requestControl() async -> TerminalControlRequestResult { .submitted }
    func reconnectNow() { recordedActions.append("reconnectNow") }
    func attachIfDeferred() async -> AirTTYTerminalStartResult { .started }
    func detach() async { recordedActions.append("detach") }
    @discardableResult
    func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome {
        _ = expected; recordedActions.append("close"); return .confirmedHostExit(exitCode: 0)
    }
    @discardableResult
    func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome {
        switch mode {
        case .historyOnly: recordedActions.append("forget:historyOnly")
        case .terminating: recordedActions.append("forget:terminating")
        }
        return .forgotten
    }
    func saveCheckpoint() async { recordedActions.append("saveCheckpoint") }
    func clearInputNotice() { recordedActions.append("clearInputNotice") }
    func clearRestoreGap() { recordedActions.append("clearRestoreGap") }
    func clearShellReplacedNotice() { recordedActions.append("clearShellReplacedNotice") }
}
