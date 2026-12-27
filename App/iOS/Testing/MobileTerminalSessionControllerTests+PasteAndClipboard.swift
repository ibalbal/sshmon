#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm
import UIKit

extension MobileTerminalSessionControllerTests {
    // MARK: - Test 7: P0-3 Multiline Paste Bound to Prompt-Time writeTarget

    static func testMultilinePasteTargetBindingAndDeliveryFeedback() async throws {
        let appearance = TerminalAppearanceStore(defaults: .init())
        appearance.scrollToBottomOnInput = true
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "p03")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.90", port: 22,
            username: "ops", peerNodeID: "peer-paste", peerService: .peer
        )
        let host = FakeHostView()
        let transportSpy = WriteObservingTransport()
        let transport = transportSpy.inner
        let adapter = SpyPlatformAdapter()
        let ctrl = MobileTerminalSessionController(
            title: "paste", subtitle: "ops@peer-paste", serverID: nil,
            target: target, credentialSource: nil,
            transport: transportSpy, connectionEvents: nil,
            hostView: host, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: adapter
        )
        ctrl.start()

        await transport.inject(.attached(.init(
            sessionID: "conn-p03-1", ptySessionID: "pty-p03-1", route: makePeerRoute(), resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        let history = (1...60).map { "line-\($0)" }.joined(separator: "\r\n") + "\r\n"
        let historyData = Data(history.utf8)
        await transport.inject(.output(.init(
            bytes: historyData, kind: .live, offsets: 0..<UInt64(historyData.count), shellGeneration: 1
        )))
        try await waitUntil(description: "p03 connected with scrollback") {
            ctrl.isConnectedAndControlConfirmed && ctrl.writeTarget != nil && ctrl.state.scroll.bottomLine > 0
        }

        // 7a. Prompt captures writeTarget; confirming delivers multiline payload and follows scrollToBottomOnInput.
        guard let gen1Target = ctrl.writeTarget, gen1Target.generation == 1 else {
            throw Failure("Expected gen1 writeTarget before staging multiline paste")
        }
        ctrl.lockScrollback()
        guard ctrl.state.scroll.isUserScrolling else {
            throw Failure("Expected scrollback lock before multiline paste confirm")
        }

        host.eventReceiver?.hostView(host, didRequestPaste: "echo first\necho second")
        guard let staged1 = ctrl.pendingMultilinePaste,
              staged1.lineCount == 2,
              staged1.writeTarget == gen1Target,
              transportSpy.observer.acceptedWrites.isEmpty else {
            throw Failure("Staging multiline paste must capture gen1 writeTarget without writing early")
        }

        ctrl.confirmPendingMultilinePaste()
        guard ctrl.pendingMultilinePaste == nil else {
            throw Failure("confirmPendingMultilinePaste must immediately clear pending item")
        }
        try await waitUntil(description: "p03 confirmed multiline paste delivered") {
            transportSpy.observer.acceptedWrites.count == 1 && !ctrl.state.scroll.isUserScrolling
        }
        let delivered1 = String(decoding: transportSpy.observer.acceptedWrites[0], as: UTF8.self)
        guard delivered1.contains("echo first"), delivered1.contains("echo second"),
              ctrl.pendingPresentationEvent == nil else {
            throw Failure("Confirmed multiline paste payload mismatch or unexpected failure event: \(delivered1.debugDescription)")
        }

        // 7b. P0-3 counterexample: shell replaced AFTER prompt, BEFORE confirm.
        // Old payload MUST NOT enter new shell (gen 2), and controller MUST emit .deliveryFailed.
        adapter.clipboardText = "rm -rf /old-shell-target\necho boom"
        ctrl.requestPasteFromClipboard()
        guard let stagedBeforeReplace = ctrl.pendingMultilinePaste,
              stagedBeforeReplace.writeTarget == gen1Target else {
            throw Failure("Clipboard multiline paste must capture gen1 writeTarget at prompt time")
        }
        ctrl.lockScrollback()

        await transport.inject(.shellReplaced(generation: 2))
        try await waitUntil(description: "p03 shell replaced to gen 2") {
            ctrl.state.shellReplacedNotice && ctrl.writeTarget?.generation == 2
        }
        let writesBeforeStaleConfirm = (await transport.acceptedWrites).count

        ctrl.confirmPendingMultilinePaste()
        try await waitUntil(description: "p03 stale target emits deliveryFailed") {
            ctrl.pendingPresentationEvent != nil
        }
        guard let staleEvent = ctrl.pendingPresentationEvent,
              staleEvent.kind == .deliveryFailed(reason: "会话已变化，未执行"),
              (await transport.acceptedWrites).count == writesBeforeStaleConfirm,
              ctrl.state.scroll.isUserScrolling else {
            throw Failure("Stale shell confirm must reject with zero writes and emit deliveryFailed, got event=\(String(describing: ctrl.pendingPresentationEvent))")
        }
        ctrl.consumePresentationEvent(id: staleEvent.id)

        // 7c. Replaced attachment (new sessionID / replacedSession: true) AFTER prompt, BEFORE confirm.
        guard let gen2Target = ctrl.writeTarget, gen2Target.generation == 2 else {
            throw Failure("Expected gen2 writeTarget")
        }
        host.eventReceiver?.hostView(host, didRequestPaste: "echo old-attachment\necho line2")
        guard ctrl.pendingMultilinePaste?.writeTarget == gen2Target else {
            throw Failure("Expected gen2 writeTarget on staged paste")
        }

        await transport.inject(.attached(.init(
            sessionID: "conn-p03-2", ptySessionID: "pty-p03-2", route: makePeerRoute(), resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: true, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await waitUntil(description: "p03 reattached to new PTY") {
            ctrl.writeTarget?.attachmentID == "conn-p03-2"
        }
        let writesBeforeAttachConfirm = (await transport.acceptedWrites).count

        ctrl.confirmPendingMultilinePaste()
        try await waitUntil(description: "p03 replaced attachment emits deliveryFailed") {
            ctrl.pendingPresentationEvent != nil
        }
        guard let reattachEvent = ctrl.pendingPresentationEvent,
              reattachEvent.kind == .deliveryFailed(reason: "会话已变化，未执行"),
              (await transport.acceptedWrites).count == writesBeforeAttachConfirm else {
            throw Failure("Replaced attachment confirm must reject with zero writes and emit deliveryFailed, got \(String(describing: ctrl.pendingPresentationEvent))")
        }
        ctrl.consumePresentationEvent(id: reattachEvent.id)

        // 7d. Control revoked to observer AFTER prompt, BEFORE confirm -> rejected with zero writes + failure event.
        host.eventReceiver?.hostView(host, didRequestPaste: "echo lost-control\necho line2")
        guard ctrl.pendingMultilinePaste != nil else { throw Failure("Expected staged paste before observer transition") }
        await transport.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive")))
        try await waitUntil(description: "p03 demoted to observer") {
            !ctrl.state.canWrite && ctrl.writeTarget == nil
        }
        let writesBeforeObserverConfirm = (await transport.acceptedWrites).count
        ctrl.confirmPendingMultilinePaste()
        try await waitUntil(description: "p03 observer confirm emits deliveryFailed") {
            ctrl.pendingPresentationEvent != nil
        }
        guard let observerEvent = ctrl.pendingPresentationEvent,
              case .deliveryFailed(let observerReason) = observerEvent.kind,
              !observerReason.isEmpty,
              (await transport.acceptedWrites).count == writesBeforeObserverConfirm else {
            throw Failure("Observer confirm must fail with deliveryFailed and 0 writes, got \(String(describing: ctrl.pendingPresentationEvent))")
        }
        ctrl.consumePresentationEvent(id: observerEvent.id)

        // 7e. Staging multiline paste while unwritable (writeTarget == nil) must NOT stage dangling bar; emits deliveryFailed.
        adapter.clipboardText = "echo blocked-stage\necho line2"
        ctrl.requestPasteFromClipboard()
        guard ctrl.pendingMultilinePaste == nil,
              let blockedStageEvent = ctrl.pendingPresentationEvent,
              case .deliveryFailed = blockedStageEvent.kind else {
            throw Failure("Staging multiline paste without writeTarget must emit deliveryFailed without staging bar")
        }
        ctrl.consumePresentationEvent(id: blockedStageEvent.id)

        // 7f. Cancel clears staged item cleanly with 0 writes and 0 presentation events.
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        try await waitUntil(description: "p03 restored to controller") { ctrl.writeTarget != nil }
        host.eventReceiver?.hostView(host, didRequestPaste: "echo cancel-me\necho line2")
        guard ctrl.pendingMultilinePaste != nil else { throw Failure("Expected staged paste before cancel") }
        ctrl.cancelPendingMultilinePaste()
        guard ctrl.pendingMultilinePaste == nil,
              ctrl.pendingPresentationEvent == nil,
              (await transport.acceptedWrites).count == writesBeforeObserverConfirm else {
            throw Failure("Cancel must clear pending paste with 0 writes and 0 events")
        }

        await ctrl.detach()
    }

    // MARK: - Test 8: P1-2 OSC 52 ConfirmToast Clipboard Copy (Confirm, Cancel, Timeout & Policy)

    static func testOSC52ClipboardConfirmationLifecycle() async throws {
        let appearance = TerminalAppearanceStore(defaults: .init())
        guard appearance.osc52Policy == .confirmToast else {
            throw Failure("Default TerminalAppearanceStore.osc52Policy must be .confirmToast")
        }
        let (checkpoints, dir) = try makeTempCheckpointStore(tag: "p12")
        defer { removeTempDirectory(dir) }

        let target = AirTTYConnectionTarget(
            serverID: UUID().uuidString, host: "198.51.100.91", port: 22,
            username: "ops", peerNodeID: "peer-osc52", peerService: .peer
        )
        let host = FakeHostView()
        let transport = FakeTerminalPTYTransport()
        let adapter = SpyPlatformAdapter()
        let ctrl = MobileTerminalSessionController(
            title: "osc52", subtitle: "ops@peer-osc52", serverID: nil,
            target: target, credentialSource: nil,
            transport: transport, connectionEvents: nil,
            hostView: host, appearanceStore: appearance,
            checkpoints: checkpoints, checkpointing: nil,
            hostingResolver: MobileHostingResolver(target: target),
            platformAdapter: adapter
        )
        let driving: any MobileTerminalSessionDriving = ctrl
        guard ctrl.core.provenance == .remote, ctrl.core.queryResponsePolicy == .remoteSafe else {
            throw Failure("Mobile remote session must default to .remote provenance and .remoteSafe query policy")
        }
        ctrl.start()

        func osc52Data(_ text: String) -> Data {
            Data("\u{001B}]52;c;\(Data(text.utf8).base64EncodedString())\u{0007}".utf8)
        }

        // 8a. Replay OSC 52 stays suppressed (no prompt, no clipboard write).
        let replayBytes = osc52Data("from-replay")
        let replayEnd = UInt64(replayBytes.count)
        await transport.inject(.attached(.init(
            sessionID: "conn-p12", ptySessionID: "pty-p12", route: makePeerRoute(), resumed: true,
            replayFrom: 0, replayUntil: replayEnd, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        await transport.inject(.output(.init(
            bytes: replayBytes, kind: .replay, offsets: 0..<replayEnd, shellGeneration: 1
        )))
        await transport.inject(.replayEnded(at: replayEnd))
        try await waitUntil(description: "p12 replay parsed") {
            ctrl.core.metrics.parsedOffset >= replayEnd
        }
        guard ctrl.pendingPresentationEvent == nil, adapter.writtenClipboardTexts.isEmpty else {
            throw Failure("Replay OSC 52 must neither emit prompt nor write clipboard")
        }

        var nextOffset = replayEnd
        func injectLiveOSC52(_ text: String) async {
            let data = osc52Data(text)
            let start = nextOffset
            nextOffset += UInt64(data.count)
            await transport.inject(.output(.init(
                bytes: data, kind: .live, offsets: start..<nextOffset, shellGeneration: 1
            )))
        }

        // 8b. Confirm path: emits .clipboardCopyRequest, does NOT write until confirmed,
        // works even after UI consumes presentation event, ignores wrong ID and duplicate confirms.
        await injectLiveOSC52("secret-line-1\nsecret-line-2")
        try await waitUntil(description: "p12 confirm prompt emitted") {
            if case .clipboardCopyRequest = ctrl.pendingPresentationEvent?.kind { return true }
            return false
        }
        guard let confirmEvent = ctrl.pendingPresentationEvent,
              case .clipboardCopyRequest(let confirmID, let confirmPreview) = confirmEvent.kind,
              confirmPreview == "secret-line-1 ↵ secret-line-2",
              adapter.writtenClipboardTexts.isEmpty,
              adapter.activeTimerCount == 1 else {
            throw Failure("ConfirmToast must emit sanitized preview, arm timeout, and hold clipboard until confirmed")
        }
        // UI consumes the one-shot presentation event to render the toast, then user confirms.
        driving.consumePresentationEvent(id: confirmEvent.id)
        guard ctrl.pendingPresentationEvent == nil else {
            throw Failure("Consuming presentation event must clear pendingPresentationEvent")
        }
        driving.confirmClipboardCopy(id: UUID())
        guard adapter.writtenClipboardTexts.isEmpty, adapter.activeTimerCount == 1 else {
            throw Failure("Mismatched ID must not confirm or cancel pending clipboard request")
        }
        driving.confirmClipboardCopy(id: confirmID)
        try await waitUntil(description: "p12 timer cancelled after confirm") {
            adapter.activeTimerCount == 0
        }
        guard adapter.writtenClipboardTexts == ["secret-line-1\nsecret-line-2"] else {
            throw Failure("Confirming OSC 52 must write full original text, got \(adapter.writtenClipboardTexts)")
        }
        // Duplicate confirm is a no-op.
        driving.confirmClipboardCopy(id: confirmID)
        guard adapter.writtenClipboardTexts.count == 1 else {
            throw Failure("Duplicate confirm must not write clipboard twice")
        }

        // 8c. Cancel path: discards text, clears event, cancels timer, late confirm does nothing.
        await injectLiveOSC52("do-not-copy")
        try await waitUntil(description: "p12 cancel prompt emitted") {
            if case .clipboardCopyRequest = ctrl.pendingPresentationEvent?.kind { return true }
            return false
        }
        guard case .clipboardCopyRequest(let cancelID, let cancelPreview) = ctrl.pendingPresentationEvent?.kind,
              cancelPreview == "do-not-copy" else {
            throw Failure("Expected cancel prompt preview 'do-not-copy'")
        }
        driving.cancelClipboardCopy(id: UUID())
        guard ctrl.pendingPresentationEvent != nil else {
            throw Failure("Wrong ID must not cancel active clipboard copy request")
        }
        driving.cancelClipboardCopy(id: cancelID)
        try await waitUntil(description: "p12 timer cancelled after cancel") {
            adapter.activeTimerCount == 0
        }
        guard ctrl.pendingPresentationEvent == nil,
              adapter.writtenClipboardTexts == ["secret-line-1\nsecret-line-2"] else {
            throw Failure("Cancelling OSC 52 must clear event and never write clipboard")
        }
        driving.confirmClipboardCopy(id: cancelID)
        guard adapter.writtenClipboardTexts == ["secret-line-1\nsecret-line-2"] else {
            throw Failure("Late confirm after cancel must be ignored")
        }

        // 8d. Timeout path: deterministic timer expiry discards text and clears event; late confirm ignored.
        await injectLiveOSC52("expires-soon")
        try await waitUntil(description: "p12 timeout prompt emitted") {
            if case .clipboardCopyRequest = ctrl.pendingPresentationEvent?.kind { return true }
            return false
        }
        guard case .clipboardCopyRequest(let expireID, _) = ctrl.pendingPresentationEvent?.kind,
              adapter.activeTimerCount == 1 else {
            throw Failure("Expected armed timeout timer for OSC 52 prompt")
        }
        adapter.fireScheduledTimers()
        guard ctrl.pendingPresentationEvent == nil,
              adapter.writtenClipboardTexts == ["secret-line-1\nsecret-line-2"] else {
            throw Failure("Timeout must clear event and discard clipboard text")
        }
        driving.confirmClipboardCopy(id: expireID)
        guard adapter.writtenClipboardTexts == ["secret-line-1\nsecret-line-2"] else {
            throw Failure("Late confirm after timeout must not write clipboard")
        }

        // 8e. Superseding request invalidates old ID and cancels old timer; preview strips BiDi/controls.
        await injectLiveOSC52("first-stale")
        try await waitUntil(description: "p12 first request emitted") {
            if case .clipboardCopyRequest = ctrl.pendingPresentationEvent?.kind { return true }
            return false
        }
        guard case .clipboardCopyRequest(let id1, _) = ctrl.pendingPresentationEvent?.kind else {
            throw Failure("Missing first superseded request ID")
        }
        await injectLiveOSC52("hi\u{202E}evil\u{0007}ok")
        try await waitUntil(description: "p12 second request supersedes first") {
            if case .clipboardCopyRequest(let currentID, _) = ctrl.pendingPresentationEvent?.kind {
                return currentID != id1
            }
            return false
        }
        guard case .clipboardCopyRequest(let id2, let sanitizedPreview) = ctrl.pendingPresentationEvent?.kind,
              sanitizedPreview == "hievilok" else {
            throw Failure("Superseding request must sanitize BiDi/control chars in preview, got \(String(describing: ctrl.pendingPresentationEvent))")
        }
        driving.confirmClipboardCopy(id: id1)
        guard adapter.writtenClipboardTexts.count == 1 else {
            throw Failure("Superseded ID must not confirm new request")
        }
        driving.confirmClipboardCopy(id: id2)
        guard adapter.writtenClipboardTexts.last == "hi\u{202E}evil\u{0007}ok" else {
            throw Failure("Confirming current ID must write original payload")
        }

        // 8f. .allow writes immediately without prompt; .block drops silently.
        appearance.osc52Policy = .allow
        _ = await ctrl.applyCurrentConfiguration()
        await injectLiveOSC52("allow-direct")
        try await waitUntil(description: "p12 allow writes directly") {
            adapter.writtenClipboardTexts.contains("allow-direct")
        }
        guard ctrl.pendingPresentationEvent == nil else {
            throw Failure(".allow policy must not emit confirmation prompt")
        }

        appearance.osc52Policy = .block
        _ = await ctrl.applyCurrentConfiguration()
        let writesBeforeBlock = adapter.writtenClipboardTexts.count
        await injectLiveOSC52("blocked-secret")
        let blockedTargetOffset = nextOffset
        try await waitUntil(description: "p12 block parsed") {
            ctrl.core.metrics.parsedOffset >= blockedTargetOffset
        }
        guard adapter.writtenClipboardTexts.count == writesBeforeBlock,
              ctrl.pendingPresentationEvent == nil else {
            throw Failure(".block policy must neither copy nor prompt")
        }

        // 8g. Detach clears any pending clipboard confirmation and cancels its timer.
        appearance.osc52Policy = .confirmToast
        _ = await ctrl.applyCurrentConfiguration()
        await injectLiveOSC52("pending-at-detach")
        try await waitUntil(description: "p12 pending before detach") {
            if case .clipboardCopyRequest = ctrl.pendingPresentationEvent?.kind { return true }
            return false
        }
        guard case .clipboardCopyRequest(let detachID, _) = ctrl.pendingPresentationEvent?.kind else {
            throw Failure("Missing request ID before detach")
        }
        await ctrl.detach()
        try await waitUntil(description: "p12 timer cancelled on detach") {
            adapter.activeTimerCount == 0
        }
        driving.confirmClipboardCopy(id: detachID)
        guard !adapter.writtenClipboardTexts.contains("pending-at-detach") else {
            throw Failure("Confirm after detach must be ignored")
        }
    }
}
#endif
