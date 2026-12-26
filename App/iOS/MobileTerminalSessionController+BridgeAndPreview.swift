import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import UIKit

// MARK: - Core Actions, State Observation, Snippet Projections & Debug Preview Builder

extension TerminalSnippet {
    var asHostSnippet: MobileTerminalHostSnippet {
        MobileTerminalHostSnippet(
            id: id.uuidString, title: title, command: commandTemplate, category: category,
            requiresVariableInput: requiresVariableInput, autoExecute: autoExecute
        )
    }
}

extension TerminalSnippetStore {
    var hostSnippets: [MobileTerminalHostSnippet] { snippets.map(\.asHostSnippet) }
}

extension MobileTerminalSessionController {
    // MARK: - Input, Delivery, Snippets, Maintenance, Scroll, Search & Snapshot Actions

    public func send(_ input: TerminalInput) {
        guard !isShareCollabLocked else { return }
        core.send(input)
    }

    public func paste(_ text: String) {
        guard !text.isEmpty, !isShareCollabLocked else { return }
        core.paste(text)
    }

    private static let maxOSC52ClipboardBytes = 1_048_576
    private static let clipboardCopyConfirmationTimeout: Duration = .seconds(15)
    private static let maxClipboardPreviewCharacters = 80

    public func confirmPendingMultilinePaste() {
        guard let pending = pendingMultilinePaste else { return }
        pendingMultilinePaste = nil
        guard !isShareCollabLocked else {
            emitPresentationEvent(.deliveryFailed(reason: "当前共享会话为只读模式，未执行"))
            return
        }
        let target = pending.writeTarget
        let text = pending.text
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingDeliveryTasks.removeValue(forKey: taskID) }
            let result = await self.deliver(.paste(text, requireBracketedForMultiline: false), to: target)
            guard !Task.isCancelled else { return }
            if case .written = result {
                self.bridge.revealInsertionPointAfterConfirmedInput()
            } else if let reason = Self.deliveryFailureReason(for: result, currentLink: self.core.state.link) {
                self.emitPresentationEvent(.deliveryFailed(reason: reason))
            }
        }
        pendingDeliveryTasks[taskID] = task
    }

    public func cancelPendingMultilinePaste() { pendingMultilinePaste = nil }

    public func requestPasteFromClipboard() {
        guard let raw = platformAdapter.readClipboardText(), !raw.isEmpty else { return }
        handlePasteRequest(raw)
    }

    func handlePasteRequest(_ raw: String) {
        guard !isShareCollabLocked else {
            emitPresentationEvent(.deliveryFailed(reason: "当前共享会话为只读模式，未执行"))
            return
        }
        let inspected = MobileTerminalPasteSanitizer.inspect(raw)
        guard !inspected.sanitizedText.isEmpty else { return }
        if inspected.isMultiline {
            guard let target = core.writeTarget else {
                emitPresentationEvent(.deliveryFailed(reason: Self.unavailableWriteTargetReason(for: core.state)))
                return
            }
            pendingMultilinePaste = PendingMultilinePasteItem(
                text: inspected.sanitizedText,
                lineCount: inspected.lineCount,
                writeTarget: target
            )
        } else {
            paste(inspected.sanitizedText)
            if core.state.canWrite && !core.state.isHistoryOnly {
                bridge.revealInsertionPointAfterConfirmedInput()
            }
        }
    }

    public func confirmClipboardCopy(id: UUID) {
        guard let pending = pendingClipboardCopy, pending.id == id else { return }
        pendingClipboardCopy = nil
        pending.cancelTimer?()
        consumePresentationEvent(id: pending.eventID)
        platformAdapter.writeClipboardText(pending.text)
    }

    public func cancelClipboardCopy(id: UUID) {
        guard let pending = pendingClipboardCopy, pending.id == id else { return }
        pendingClipboardCopy = nil
        pending.cancelTimer?()
        consumePresentationEvent(id: pending.eventID)
    }

    func handleOSC52ClipboardCopy(_ request: TerminalClipboardRequest) {
        guard !core.state.isHistoryOnly else { return }
        if case .ended = core.state.link { return }
        guard !request.data.isEmpty,
              request.data.count <= Self.maxOSC52ClipboardBytes,
              let text = String(data: request.data, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        guard request.requiresConfirmation else {
            platformAdapter.writeClipboardText(text)
            return
        }
        clearPendingClipboardCopy()
        let requestID = UUID()
        let preview = Self.makeClipboardCopyPreview(for: text, byteCount: request.data.count)
        let eventID = emitPresentationEvent(.clipboardCopyRequest(id: requestID, preview: preview))
        pendingClipboardCopy = PendingClipboardCopy(id: requestID, eventID: eventID, text: text, cancelTimer: nil)
        let cancelTimer = platformAdapter.scheduleMainOneShot(after: Self.clipboardCopyConfirmationTimeout) { [weak self] in
            self?.cancelClipboardCopy(id: requestID)
        }
        if pendingClipboardCopy?.id == requestID {
            pendingClipboardCopy?.cancelTimer = cancelTimer
        } else {
            cancelTimer()
        }
    }

    func clearPendingClipboardCopy() {
        guard let pending = pendingClipboardCopy else { return }
        pendingClipboardCopy = nil
        pending.cancelTimer?()
        consumePresentationEvent(id: pending.eventID)
    }

    func cancelPendingDeliveries() {
        let tasks = pendingDeliveryTasks.values
        pendingDeliveryTasks.removeAll()
        for task in tasks { task.cancel() }
    }

    private static func unavailableWriteTargetReason(for state: TerminalSessionState) -> String {
        if state.isHistoryOnly { return "当前为只读历史画面，未执行" }
        switch state.link {
        case .ended:
            return "会话已关闭，未执行"
        case .restored, .connecting, .reconnecting, .daemonRestarting:
            return "会话未连接，未执行"
        case .attached:
            return "当前无写入权限，未执行"
        }
    }

    private static func deliveryFailureReason(
        for result: TerminalDeliveryResult,
        currentLink: TerminalSessionState.Link
    ) -> String? {
        switch result {
        case .written:
            return nil
        case .rejected(let rejection):
            switch rejection {
            case .staleGeneration, .wrongSession:
                return "会话已变化，未执行"
            case .notAttached:
                if case .attached = currentLink { return "会话已变化，未执行" }
                return "会话未连接，未执行"
            case .notWritable:
                return "当前无写入权限，未执行"
            case .bracketedPasteRequired:
                return "当前未开启括号粘贴模式，未执行"
            case .queueFull:
                return "输入队列已满，未执行"
            case .closed:
                return "会话已关闭，未执行"
            case .notSent:
                return "投递已取消，未执行"
            case .empty:
                return "内容为空，未执行"
            }
        case .indeterminate(let error):
            return "发送过程中连接中断，结果未知：\(error.message)"
        }
    }

    private static func makeClipboardCopyPreview(for text: String, byteCount: Int) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ↵ ")
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .replacingOccurrences(of: "\r", with: " ↵ ")
        let sanitized = String(singleLine.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F
                && !(0x80...0x9F).contains(v)
                && v != 0x2028 && v != 0x2029
                && !(0x202A...0x202E).contains(v)
                && !(0x2066...0x2069).contains(v)
                && v != 0xFEFF
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return "(\(byteCount) B)" }
        if sanitized.count > maxClipboardPreviewCharacters {
            return String(sanitized.prefix(maxClipboardPreviewCharacters)) + "…"
        }
        return sanitized
    }

    public func deliver(_ request: TerminalDeliveryRequest, to target: TerminalWriteTarget) async -> TerminalDeliveryResult {
        guard !isShareCollabLocked else { return .rejected(.notWritable) }
        return await core.deliver(request, to: target)
    }

    public func syncCustomSnippets(_ snippets: [TerminalSnippet]) { bridge.updateCustomSnippets(snippets) }

    public func syncToolbarSnippets(from store: TerminalSnippetStore) { syncCustomSnippets(store.snippets) }

    public func selectCustomSnippet(_ snippet: TerminalSnippet) {
        if snippet.requiresVariableInput {
            emitPresentationEvent(.openSnippets(parameterSnippet: snippet))
        } else {
            sendCommandText(snippet.commandTemplate, executeImmediately: snippet.autoExecute)
        }
    }

    public func sendCommandText(_ command: String, executeImmediately: Bool) {
        guard !command.isEmpty, !isShareCollabLocked else { return }
        send(.text(executeImmediately ? (command + "\r") : command))
    }

    public func clearScrollback() { core.clearScrollback() }
    public func resetTerminalModes() { core.resetTerminalModes() }

    public func lockScrollback() {
        guard canLockScrollback else { return }
        bridge.resetSubrowOffsetAtomically()
        core.scroll(.lines(-1))
    }

    public func scrollToBottom() {
        bridge.resetSubrowOffsetAtomically()
        bridge.panToVerticalBottomIfNeeded()
        core.scroll(.toBottom)
    }

    @discardableResult
    public func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        let summary = await core.search(query)
        if summary.status != .superseded { searchSummary = summary }
        return summary
    }

    @discardableResult
    public func moveSearch(_ direction: TerminalSearchDirection) async -> TerminalSearchSummary {
        let summary = await core.moveSearch(direction, generation: searchSummary.generation)
        if summary.status != .superseded { searchSummary = summary }
        return summary
    }

    public func selectedText() async -> String? { await core.selectedText() }
    public func screenText(range: TerminalTextRange) async -> String { await core.screenText(range: range) }

    func captureTextSnapshot(maxScrollbackLines: Int) async -> MobileTerminalTextSnapshot {
        let scroll = core.state.scroll
        let rows = max(1, remoteGridSize.rows)
        let visibleText: String
        if let presented = hostView.presentedSnapshot {
            visibleText = presented.visibleText()
        } else {
            let visStart = max(0, scroll.topLine)
            visibleText = await core.screenText(
                range: TerminalTextRange(startRow: visStart, startCol: 0, endRow: visStart + rows - 1, endCol: Int.max)
            )
        }
        let limit = max(1, maxScrollbackLines)
        let lastRow = max(0, scroll.bottomLine + rows - 1)
        let startRow = max(0, lastRow - limit + 1)
        let scrollbackText = await core.screenText(
            range: TerminalTextRange(startRow: startRow, startCol: 0, endRow: lastRow, endCol: Int.max)
        )
        return MobileTerminalTextSnapshot(visibleText: visibleText, scrollbackText: scrollbackText)
    }

    // MARK: - Notice Clearing, Presentation Events & Internal Bridge Helpers

    public func clearInputNotice() { core.clearInputNotice() }
    public func clearRestoreGap() { core.clearRestoreGap() }
    public func clearShellReplacedNotice() { core.clearShellReplacedNotice() }
    public func clearCloseOutcome() { core.clearCloseOutcome() }
    public func clearReconnectFailure() { core.clearReconnectFailure() }
    public func consumeFeedbackEvents(through sequence: UInt64) { core.consumeFeedbackEvents(through: sequence) }

    @discardableResult
    func emitPresentationEvent(_ kind: MobileTerminalPresentationEvent.Kind) -> UInt64 {
        nextPresentationEventID &+= 1
        let id = nextPresentationEventID
        pendingPresentationEvent = MobileTerminalPresentationEvent(id: id, kind: kind)
        return id
    }

    func consumePresentationEvent(id: UInt64) {
        if pendingPresentationEvent?.id == id { pendingPresentationEvent = nil }
    }

    func updateGridDimensions(cols: Int, rows: Int) {
        if currentCols != cols { currentCols = cols }
        if currentRows != rows { currentRows = rows }
    }

    func updateViewportTransform(_ transform: TerminalViewportTransform, isManualScaleActive: Bool) {
        if viewportTransform != transform { viewportTransform = transform }
        if isManualViewportScaleActive != isManualScaleActive {
            isManualViewportScaleActive = isManualScaleActive
        }
    }

    func updateTwoFingerViewportPanActive(_ isActive: Bool) {
        if isTwoFingerViewportPanActive != isActive {
            isTwoFingerViewportPanActive = isActive
        }
    }

    func incrementFontHUDRevision() { fontHUDRevision &+= 1 }

    func applyPinchTargetFontSize(_ target: CGFloat) {
        let clamped = MobileTerminalAppearancePolicy.clampDisplayFontSize(target)
        guard abs(clamped - effectiveFontSize) >= 0.25 else { return }
        temporaryFontSizeOffset = MobileTerminalAppearancePolicy.quantizeHalfPoint(clamped - currentBaselineDisplayFontSize)
        fontHUDRevision &+= 1
        if clamped <= MobileTerminalAppearancePolicy.minDisplayFontSize
            || clamped >= MobileTerminalAppearancePolicy.maxDisplayFontSize {
            fontBoundaryHitCount &+= 1
        }
        syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
    }

    func restoreTemporaryFontSizeOffset(_ offset: CGFloat) { temporaryFontSizeOffset = offset }

    func syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: Bool) {
        guard let config = bridge.preparePresentationAndConfiguration(emitHUDIfFontChanged: emitHUDIfFontChanged) else {
            return
        }
        pendingConfigTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.core.applyConfiguration(config)
        }
    }

    // MARK: - Core State & Connection Event Observation

    func observeCoreState() {
        let core = self.core
        withObservationTracking {
            _ = core.state
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.handleCoreStateDidChange() }
            }
        }
    }

    private func handleCoreStateDidChange() {
        observeCoreState()
        let current = core.state
        bridge.pushInteractionContext(from: current)

        let linkChanged = (lastObservedLink != current.link)
        let previousActivity = lastObservedActivity
        let activityChanged = (previousActivity != current.activity)
        lastObservedLink = current.link
        lastObservedActivity = current.activity

        switch current.link {
        case .attached(let info):
            if linkChanged { workspaceDelegate?.sessionDidAttach(self) }
            hasEverAttachedConnection = true
            reconnectingStartedAt = nil
            if observedConnectionSessionID != info.sessionID { observeConnectionSession(info.sessionID) }
        case .reconnecting:
            if reconnectingStartedAt == nil { reconnectingStartedAt = Date() }
        case .daemonRestarting:
            stopConnectionObserver()
            reconnectingStartedAt = nil
        case .ended(_, let error):
            clearPendingClipboardCopy()
            stopConnectionObserver()
            reconnectingStartedAt = nil
            if let error, !hasEverAttachedConnection, requestSource == .foreground, !reportedOpenFailure {
                reportedOpenFailure = true
                platformAdapter.reportOpenFailure(error, host: title, username: target.username, owner: id)
            }
        case .restored, .connecting:
            break
        }

        if linkChanged || activityChanged { workspaceDelegate?.sessionDidChangeLifecycleOrActivity(self) }

        if activityChanged, hasEverAttachedConnection, !current.isHistoryOnly, case .attached = current.link {
            if current.activity == .waitingApproval && previousActivity != .waitingApproval {
                platformAdapter.deliverNotification(
                    session: self, title: "AI 待拍板 · \(title)",
                    body: current.approvalHint?.summary ?? "等待你的确认", isApprovalRequired: true
                )
            } else if current.activity == .idlePrompt,
                      previousActivity == .runningCommand || previousActivity == .waitingApproval {
                platformAdapter.deliverNotification(
                    session: self, title: "AI 任务已完成 · \(title)",
                    body: "终端已回到交互就绪状态", isApprovalRequired: false
                )
            }
        }
    }

    func observeConnectionSession(_ sessionID: String) {
        stopConnectionObserver()
        guard let connectionEvents else { return }
        observedConnectionSessionID = sessionID
        sessionObserverTask = Task { @MainActor [weak self] in
            for await snapshot in await connectionEvents.session(sessionID) {
                guard !Task.isCancelled, let self, self.observedConnectionSessionID == sessionID else { return }
                let previousRoute = self.sessionSnapshot?.route
                self.sessionSnapshot = snapshot
                if previousRoute != snapshot?.route {
                    self.workspaceDelegate?.sessionDidChangeLifecycleOrActivity(self)
                }
            }
        }
    }

    func stopConnectionObserver() {
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedConnectionSessionID = nil
        sessionSnapshot = nil
    }
}

#if DEBUG
extension MobileTerminalSessionController {
    public enum PreviewLinkKind: Sendable, Equatable {
        case connected, connecting, observer(controllerName: String), failed(String)
    }

    public static func makePreviewSession(
        title: String, subtitle: String = "deploy@prod-01:22", target: AirTTYConnectionTarget? = nil,
        route: AirTTYRoute? = nil, linkKind: PreviewLinkKind = .connected, cols: Int = 120, rows: Int = 40,
        sampleOutput: String? = nil, hostView: any MobileTerminalHostView,
        appearanceStore: TerminalAppearanceStore, checkpoints: TerminalCheckpointStore,
        platformAdapter: any MobileTerminalPlatformAdapting = LiveMobileTerminalPlatformAdapter()
    ) -> MobileTerminalSessionController {
        let resolvedTarget = target ?? AirTTYConnectionTarget(serverID: UUID().uuidString, host: title, port: 22, username: "deploy")
        let resolvedRoute = route ?? AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 12, observedAt: Date())
        let ptyID = resolvedTarget.peerService == .peer ? "preview-pty-\(UUID().uuidString.prefix(6))" : nil
        var script: [AirTTYTerminalEvent] = []
        let attached = AirTTYTerminalAttachedInfo(
            sessionID: "preview-\(UUID().uuidString)", ptySessionID: ptyID, route: resolvedRoute,
            resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )
        switch linkKind {
        case .connected:
            script = [.attached(attached), .controlChanged(.init(role: .controller, writeMode: "exclusive"))]
        case .observer(let name):
            script = [.attached(attached), .controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: name))]
        case .connecting:
            script = []
        case .failed(let message):
            script = [.ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: message))]
        }
        if let sampleOutput, !sampleOutput.isEmpty, case .connected = linkKind {
            let data = Data(sampleOutput.utf8)
            script.append(.outputSize(cols: max(2, cols), rows: max(1, rows), atOffset: 0))
            script.append(.output(.init(bytes: data, kind: .live, offsets: 0..<UInt64(data.count), shellGeneration: 1)))
        } else if let sampleOutput, !sampleOutput.isEmpty, case .observer = linkKind {
            let data = Data(sampleOutput.utf8)
            script.append(.outputSize(cols: max(2, cols), rows: max(1, rows), atOffset: 0))
            script.append(.output(.init(bytes: data, kind: .live, offsets: 0..<UInt64(data.count), shellGeneration: 1)))
        }
        let controller = MobileTerminalSessionController(
            title: title, subtitle: subtitle, serverID: UUID(uuidString: resolvedTarget.serverID),
            target: resolvedTarget, credentialSource: nil, transport: FakeTerminalPTYTransport(script: script),
            connectionEvents: nil, hostView: hostView, appearanceStore: appearanceStore,
            checkpoints: checkpoints, checkpointing: nil, hostingResolver: MobileHostingResolver(target: resolvedTarget),
            initialSize: TerminalSize(cols: cols, rows: rows), platformAdapter: platformAdapter
        )
        controller.start()
        return controller
    }
}
#endif
