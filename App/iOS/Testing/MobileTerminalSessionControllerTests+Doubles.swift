#if DEBUG
import CoreGraphics
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import UIKit

extension MobileTerminalSessionControllerTests {
    @MainActor
    final class FakeHostView: UIView, MobileTerminalHostView {
        weak var eventReceiver: (any MobileTerminalHostEventReceiver)?

        private(set) var boundSources: [TerminalRenderSource] = []
        private(set) var lastClearColor: TerminalLinearColor?
        private(set) var unbindCount = 0
        private(set) var presentations: [TerminalPresentationState] = []
        private(set) var policies: [TerminalSurfacePolicyState] = []
        private(set) var interactionContexts: [MobileTerminalHostInteractionContext] = []
        private(set) var cancelScrollInertiaCount = 0
        private(set) var clearIMECount = 0
        private(set) var customSnippets: [MobileTerminalHostSnippet] = []
        private(set) var isHostFirstResponder = false
        private(set) var resetViewportZoomCount = 0
        var minReadableFontPointSize: Double = MobileTerminalViewportGeometry.defaultMinReadableFontPointSize
        var stubbedViewportTransform: TerminalViewportTransform?
        var stubbedAllowOuterPaging: Bool?

        var stubbedPresentedSnapshot: TerminalPresentedSnapshot?
        var stubbedDiagnostics = TerminalRenderDiagnosticsSnapshot()
        var visibilityState = MobileTerminalHostVisibilityState(
            isMountedInWindow: true,
            isVisible: true,
            drawableSize: TerminalPixelSize(width: 1170, height: 1800),
            scale: 3.0,
            displayMaxRefreshRateHz: 120,
            contentInsets: TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        )

        var presentedSnapshot: TerminalPresentedSnapshot? { stubbedPresentedSnapshot }
        var renderDiagnostics: TerminalRenderDiagnosticsSnapshot { stubbedDiagnostics }

        func bind(to renderSource: TerminalRenderSource, clearColor: TerminalLinearColor?) {
            boundSources.append(renderSource)
            lastClearColor = clearColor
        }

        func unbindRenderSource() {
            unbindCount += 1
            stubbedPresentedSnapshot = nil
            cancelScrollInertiaCount += 1
            clearIMECount += 1
        }

        func applyPresentation(_ presentation: TerminalPresentationState) { presentations.append(presentation) }
        func applyPolicy(_ policy: TerminalSurfacePolicyState) { policies.append(policy) }

        func applyInteractionContext(_ context: MobileTerminalHostInteractionContext) {
            interactionContexts.append(context)
            if context.isAlternateScreen { cancelScrollInertiaCount += 1 }
        }

        func computeLayoutSnapshot(
            for font: TerminalFontDescription,
            revision: UInt64,
            subrowOffset: Double
        ) -> TerminalLayoutSnapshot? {
            guard !visibilityState.drawableSize.isEmpty else { return nil }
            let metrics = TerminalCellMetrics(
                widthPoints: max(6.0, font.pointSize * 0.6),
                heightPoints: max(12.0, font.pointSize * font.lineHeightMultiplier * 1.2),
                scale: visibilityState.scale,
                baselinePoints: font.pointSize,
                underlineThicknessPoints: 1.0,
                underlineOffsetPoints: 2.0
            )
            let grid = TerminalLayoutSnapshot.computeGridDimensions(
                drawableSize: visibilityState.drawableSize,
                scale: visibilityState.scale,
                cellMetrics: metrics,
                contentInsets: visibilityState.contentInsets
            )
            return TerminalLayoutSnapshot(
                revision: revision,
                drawableSize: visibilityState.drawableSize,
                scale: visibilityState.scale,
                cellMetrics: metrics,
                columns: max(2, grid.columns),
                rows: max(1, grid.rows),
                contentInsets: visibilityState.contentInsets,
                subrowOffset: subrowOffset
            )
        }

        func cancelScrollInertiaAndResetSubrowOffset() { cancelScrollInertiaCount += 1 }
        func clearIMEComposition() { clearIMECount += 1 }
        func updateCustomSnippets(_ snippets: [MobileTerminalHostSnippet]) { customSnippets = snippets }

        @discardableResult
        func requestHostFocus() -> Bool {
            guard visibilityState.isMountedInWindow,
                  !(interactionContexts.last?.isHistoryOnly ?? false) else { return false }
            isHostFirstResponder = true
            eventReceiver?.hostView(self, didChangeFocus: true)
            return true
        }

        @discardableResult
        func resignHostFocus() -> Bool {
            isHostFirstResponder = false
            eventReceiver?.hostView(self, didChangeFocus: false)
            return true
        }

        var viewportTransform: TerminalViewportTransform {
            if let stubbedViewportTransform { return stubbedViewportTransform }
            guard let last = presentations.last else { return .identity }
            let ctx = interactionContexts.last
            let layout = last.layout.layout
            return TerminalViewportTransform.compute(
                gridCols: ctx?.authoritativeColumns ?? layout.columns,
                gridRows: ctx?.authoritativeRows ?? layout.rows,
                cellWidthPoints: layout.cellMetrics.widthPoints,
                cellHeightPoints: layout.cellMetrics.heightPoints,
                viewportBoundsPoints: layout.viewportBoundsPoints,
                contentInsets: last.transform.contentInsets,
                minViewportScale: last.transform.minViewportScale,
                manualViewportScale: last.transform.manualViewportScale,
                requestedPanOffset: last.transform.panOffset
            )
        }

        var manualViewportScale: Double? { presentations.last?.transform.manualViewportScale }

        func resetViewportZoom() {
            resetViewportZoomCount += 1
            eventReceiver?.hostViewDidRequestResetViewportZoom(self)
        }

        @Observable @MainActor
        final class RevealTracker {
            var count = 0
        }
        private let revealTracker = RevealTracker()
        var revealInsertionPointCount: Int { revealTracker.count }
        func revealInsertionPointAfterAcceptedInput() {
            revealTracker.count += 1
        }

        func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
            if let stubbedAllowOuterPaging { return stubbedAllowOuterPaging }
            return MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(
                transform: viewportTransform,
                isTwoFingerPanning: false,
                translationX: translationX,
                velocityX: velocityX
            )
        }
    }

    @Observable @MainActor
    final class SpyPlatformAdapter: MobileTerminalPlatformAdapting {
        private struct ScheduledTimer {
            let id: UUID
            let delay: Duration
            let handler: @MainActor () -> Void
        }

        var clipboardText: String?
        private(set) var writtenClipboardTexts: [String] = []
        private(set) var openedURLs: [URL] = []
        private(set) var notifications: [(sessionID: UUID, title: String, body: String, isApproval: Bool)] = []
        private(set) var openFailures: [(error: AirTTYConnError, host: String, owner: UUID)] = []
        private(set) var scheduledDelays: [Duration] = []
        private(set) var cancelledTimerCount = 0
        private var activeTimers: [ScheduledTimer] = []
        var activeTimerCount: Int { activeTimers.count }
        var lowPowerEnabled = false
        var appActive = true

        func readClipboardText() -> String? { clipboardText }
        func writeClipboardText(_ text: String) {
            clipboardText = text
            writtenClipboardTexts.append(text)
        }
        func openExternalURL(_ url: URL) { openedURLs.append(url) }
        func deliverNotification(
            session: MobileTerminalSessionController,
            title: String,
            body: String,
            isApprovalRequired: Bool
        ) {
            notifications.append((session.id, title, body, isApprovalRequired))
        }
        func reportOpenFailure(_ error: AirTTYConnError, host: String, username: String, owner: UUID) {
            _ = username
            openFailures.append((error, host, owner))
        }
        func isLowPowerModeEnabled() -> Bool { lowPowerEnabled }
        func isAppActive() -> Bool { appActive }

        func scheduleMainOneShot(
            after delay: Duration,
            handler: @escaping @MainActor () -> Void
        ) -> @Sendable () -> Void {
            let timerID = UUID()
            scheduledDelays.append(delay)
            activeTimers.append(ScheduledTimer(id: timerID, delay: delay, handler: handler))
            return { [weak self] in
                let removeOnMain: @MainActor () -> Void = {
                    guard let self, let idx = self.activeTimers.firstIndex(where: { $0.id == timerID }) else { return }
                    self.activeTimers.remove(at: idx)
                    self.cancelledTimerCount += 1
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { removeOnMain() }
                } else {
                    Task { @MainActor in removeOnMain() }
                }
            }
        }

        func fireScheduledTimers() {
            let snapshot = activeTimers
            activeTimers.removeAll()
            for entry in snapshot {
                entry.handler()
            }
        }
    }

    @Observable @MainActor
    final class WriteObserver {
        private(set) var acceptedWrites: [Data] = []
        private(set) var reconnectCount: Int = 0
        nonisolated init() {}
        func record(_ writes: [Data]) { acceptedWrites = writes }
        func recordReconnect() { reconnectCount += 1 }
    }

    final class WriteObservingTransport: TerminalPTYTransport {
        let inner: FakeTerminalPTYTransport
        let observer: WriteObserver

        init(inner: FakeTerminalPTYTransport = FakeTerminalPTYTransport(), observer: WriteObserver = WriteObserver()) {
            self.inner = inner
            self.observer = observer
        }

        var events: AsyncStream<AirTTYTerminalEvent> { inner.events }

        @discardableResult
        func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
            await inner.start(intent, permit: permit)
        }

        func write(_ data: Data, token: TerminalWriteToken) async {
            await inner.write(data, token: token)
            let snapshot = await inner.acceptedWrites
            await MainActor.run { observer.record(snapshot) }
        }

        func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
            let ok = await inner.writeImmediately(data, forSessionID: sessionID, token: token)
            let snapshot = await inner.acceptedWrites
            await MainActor.run { observer.record(snapshot) }
            return ok
        }

        func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
            await inner.claimControl(forSessionID: sessionID, expectedGeneration: expectedGeneration, expectedReplayLeg: expectedReplayLeg, expectedArbitrationEpoch: expectedArbitrationEpoch, size: size, isCurrent: isCurrent)
        }

        @discardableResult
        func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { await inner.resize(size, token: token) }
        func reconnectNow() async {
            await inner.reconnectNow()
            await MainActor.run { observer.recordReconnect() }
        }
        func detach() async { await inner.detach() }
        func close() async { await inner.close() }
    }

    @MainActor
    final class SpyWorkspaceDelegate: MobileTerminalSessionWorkspaceDelegate {
        private(set) var shortcuts: [MobileTerminalHostShortcut] = []
        private(set) var broadcastInputs: [TerminalInput] = []
        private(set) var lifecycleChangeCount = 0

        func session(
            _ session: MobileTerminalSessionController,
            didTriggerWorkspaceShortcut shortcut: MobileTerminalHostShortcut
        ) {
            _ = session
            shortcuts.append(shortcut)
        }

        func session(
            _ session: MobileTerminalSessionController,
            didSendBroadcastInput input: TerminalInput
        ) {
            _ = session
            broadcastInputs.append(input)
        }

        func directoryActions(for sessionID: UUID) -> Set<TerminalSessionAction> { [] }
        func sessionDidAttach(_ session: MobileTerminalSessionController) { attached.append(session.id) }
        var attached: [UUID] = []
        func sessionDidChangeLifecycleOrActivity(_ session: MobileTerminalSessionController) {
            _ = session
            lifecycleChangeCount += 1
        }
    }

    static func waitUntil(
        timeout: Duration = .seconds(5),
        description: String,
        observe: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !observe() {
            guard clock.now < deadline else {
                throw Failure("Timed out waiting for: \(description)")
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                var resumed = false
                let timer = DispatchSource.makeTimerSource(queue: .main)
                let finish: @MainActor (Result<Void, Error>) -> Void = { result in
                    guard !resumed else { return }
                    resumed = true
                    timer.cancel()
                    cont.resume(with: result)
                }
                let remaining = deadline - clock.now
                let ms = max(5, Int(remaining.components.seconds * 1_000 + remaining.components.attoseconds / 1_000_000_000_000_000))
                timer.schedule(deadline: .now() + .milliseconds(ms))
                timer.setEventHandler {
                    MainActor.assumeIsolated {
                        finish(.failure(Failure("Timed out waiting for: \(description)")))
                    }
                }
                timer.resume()
                let alreadyTrue = withObservationTracking {
                    observe()
                } onChange: {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { finish(.success(())) }
                    }
                }
                if alreadyTrue { finish(.success(())) }
            }
        }
    }

    static func makeTempCheckpointStore(tag: String) throws -> (store: TerminalCheckpointStore, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-06cb-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (TerminalCheckpointStore(directory: dir), dir)
    }

    static func removeTempDirectory(_ dir: URL) {
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            assertionFailure("Failed to remove temporary test directory \(dir.path): \(error)")
        }
    }

    static func makePeerRoute() -> AirTTYRoute {
        AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 11, peerService: .peer, observedAt: Date())
    }
}
#endif
