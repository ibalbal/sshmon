import CryptoKit
import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

public enum MobileTerminalFontStore {
    public static let defaultsKey = "ios.terminal.fontSize.v1"
    public static let defaultSize: CGFloat = 13.0
    public static let minSize: CGFloat = 9.0
    public static let maxSize: CGFloat = 24.0

    public static var currentSize: CGFloat {
        let saved = UserDefaults.standard.double(forKey: defaultsKey)
        guard saved >= Double(minSize), saved <= Double(maxSize) else { return defaultSize }
        return CGFloat(saved)
    }

    public static func save(_ size: CGFloat) {
        let clamped = min(maxSize, max(minSize, size))
        UserDefaults.standard.set(Double(clamped), forKey: defaultsKey)
    }
}

// MARK: - View Delegate Bridge, Preview Builder & Deterministic Node UUID

final class SessionViewDelegateBridge: NSObject, MobileTerminalViewDelegate, @unchecked Sendable {
    weak var owner: MobileTerminalSessionController?

    private func onMain(_ body: @escaping @MainActor (MobileTerminalSessionController) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let owner else { return }
                body(owner)
            }
        } else {
            DispatchQueue.main.async { [weak owner] in
                MainActor.assumeIsolated {
                    guard let owner else { return }
                    body(owner)
                }
            }
        }
    }

    func mobileTerminalSend(source: MobileTerminalView, data: Data) {
        onMain { owner in
            guard !owner.isPTYInputLocked else { return }
            owner.sendData(data)
            owner.onBroadcastInputData?(owner, data)
        }
    }

    func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {
        onMain { $0.resize(cols: cols, rows: rows) }
    }

    func mobileTerminalSetTitle(source: MobileTerminalView, title: String) {
        onMain { owner in
            if owner.dynamicTitle != title {
                owner.dynamicTitle = title
            }
        }
    }

    func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
        onMain {
            guard !$0.isPTYInputLocked else { return }
            $0.pendingMultilinePaste = PendingMultilinePasteItem(text: text, lineCount: lineCount)
        }
    }

    func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int) {
        onMain { owner in
            if owner.isScrollLocked != isScrollLocked { owner.isScrollLocked = isScrollLocked }
            if owner.scrolledLinesFromBottom != scrolledLinesFromBottom { owner.scrolledLinesFromBottom = scrolledLinesFromBottom }
        }
    }

    func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool) {
        onMain { owner in
            if owner.isCtrlActive != isActive { owner.isCtrlActive = isActive }
        }
    }

    func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) {
        onMain { owner in
            owner.fontSize = fontSize
            MobileTerminalFontStore.save(fontSize)
            owner.onFontSizePersisted?(fontSize)
        }
    }

    func mobileTerminalOpenLink(source: MobileTerminalView, url: URL) {
        onMain { owner in
            if let host = url.host?.lowercased(),
               (host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0"),
               let port = url.port {
                owner.requestedPortForwardPort = port
                owner.isShowingPortForwardSheet = true
            } else {
                UIApplication.shared.open(url)
            }
        }
    }

    func mobileTerminalPerformShortcut(source: MobileTerminalView, action: MobileTerminalShortcutAction) {
        onMain { owner in
            switch action {
            case .toggleSearch:
                owner.isSearchBarVisible.toggle()
                if !owner.isSearchBarVisible {
                    owner.terminalView.clearSearch()
                }
            case .openTextSnapshot:
                owner.isShowingSnapshotSheet = true
            case .openSnippets:
                owner.isShowingSnippetsSheet = true
            default:
                owner.onShortcutAction?(action)
            }
        }
    }

    func mobileTerminalRequestSnapshotSheet(source: MobileTerminalView) {
        onMain { $0.isShowingSnapshotSheet = true }
    }

    func mobileTerminalRequestSnippetsSheet(source: MobileTerminalView) {
        onMain {
            $0.pendingParameterSnippet = nil
            $0.isShowingSnippetsSheet = true
        }
    }

    func mobileTerminalNotification(source: MobileTerminalView, title: String, body: String) {
        onMain { owner in
            MobileLifecycleCoordinator.shared.notifySessionEventIfNeeded(
                session: owner,
                title: title.isEmpty ? owner.title : title,
                body: body.isEmpty ? "终端收到通知" : body,
                isApprovalRequired: false
            )
        }
    }

    func mobileTerminalViewportDidUpdate(source: MobileTerminalView) {
        onMain { $0.evaluateViewportActivityThrottled() }
    }
}

extension TerminalSnippet {
    var asToolbarItem: MobileTerminalSnippetItem {
        MobileTerminalSnippetItem(id: id.uuidString, title: title, command: commandTemplate, category: category)
    }
}

extension TerminalSnippetStore {
    var toolbarItems: [MobileTerminalSnippetItem] {
        snippets.map(\.asToolbarItem)
    }
}

extension MobileTerminalSessionController {
    private var shouldPersistPTYSession: Bool {
        guard transport == .meshPeer else { return false }
        if peerNodeID == "node-preview" { return false }
        return serverID != nil || !(peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func restoreOrMintPersistentPTYSessionID(
        workspaceID: String? = nil,
        store: PersistentPTYSessionStore = .shared
    ) {
        if shouldPersistPTYSession,
           let saved = store.restoreRecord(hostID: serverID, nodeID: peerNodeID, workspaceID: workspaceID) {
            ptySessionID = saved.ptySessionID
            receivedBytes = saved.receivedBytes
            return
        }
        ptySessionID = "mpty-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
    }

    /// Forces a fresh `mpty-*` ID (used for explicit parallel / split sessions to avoid colliding with an active PTY).
    public func mintFreshPersistentPTYSessionID() {
        guard transport == .meshPeer else { return }
        ptySessionID = "mpty-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        receivedBytes = 0
    }

    /// Explicitly binds this controller to a persisted cold-launch PTY record prior to `start()`.
    public func applyPersistedPTYRecord(_ record: PersistentPTYSessionRecord) {
        guard transport == .meshPeer, !record.ptySessionID.isEmpty else { return }
        ptySessionID = record.ptySessionID
        receivedBytes = record.receivedBytes
    }

    func persistPTYSessionState(
        detached: Bool,
        workspaceID: String? = nil,
        store: PersistentPTYSessionStore = .shared
    ) {
        guard shouldPersistPTYSession, !ptySessionID.isEmpty else { return }
        let now = Date()
        let record = PersistentPTYSessionRecord(
            sessionID: id,
            ptySessionID: ptySessionID,
            hostID: serverID,
            nodeID: peerNodeID,
            workspaceID: workspaceID,
            title: dynamicTitle.isEmpty ? title : dynamicTitle,
            subtitle: subtitle,
            receivedBytes: receivedBytes,
            detachedAt: detached ? now : nil,
            updatedAt: now
        )
        store.upsert(record, now: now)
    }

    func clearPersistedPTYSessionState(store: PersistentPTYSessionStore = .shared) {
        guard shouldPersistPTYSession else { return }
        store.remove(sessionID: id)
        if !ptySessionID.isEmpty {
            store.remove(ptySessionID: ptySessionID)
        }
    }

    public func syncToolbarSnippets() {
        guard let bar = terminalView.accessoryToolbar else { return }
        bar.customSnippets = TerminalSnippetStore.shared.toolbarItems
        bar.onSelectCustomSnippet = { [weak self] item in
            guard let self else { return }
            let entry = TerminalSnippetStore.shared.snippets.first(where: { $0.id.uuidString == item.id })
            if let entry, entry.requiresVariableInput {
                self.pendingParameterSnippet = entry
                self.isShowingSnippetsSheet = true
            } else {
                self.sendCommandText(item.command, executeImmediately: entry?.autoExecute ?? true)
            }
        }
    }

    func evaluateViewportActivityThrottled(force: Bool = false) {
        let now = ContinuousClock.now
        if !force, viewportHysteresis.shouldThrottle(now: now, minInterval: .milliseconds(250)) {
            return
        }
        guard let snapshot = captureViewportSnapshot() else { return }
        guard let analysis = TerminalScreenActivityProbe.analyze(snapshot) else { return }
        if detectedLocalhostPort != analysis.detectedLocalhostPort {
            detectedLocalhostPort = analysis.detectedLocalhostPort
        }
        let update = viewportHysteresis.ingest(analysis, now: now)
        applyViewportHysteresisUpdate(update)
    }

    private func captureViewportSnapshot() -> TerminalScreenSnapshot? {
        guard let term = terminalView.terminal, !term.isSynchronizedOutputActive else { return nil }
        let rows = term.rows
        guard rows > 0 else { return nil }

        let limit = TerminalScreenActivityProbe.defaultViewportTailRows
        var collected: [(row: Int, text: String)] = []
        collected.reserveCapacity(limit)
        for row in stride(from: rows - 1, through: 0, by: -1) {
            guard let line = term.getActiveLine(row: row), line.getTrimmedLength() > 0 else {
                continue
            }
            let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                collected.append((row, text))
                if collected.count >= limit { break }
            }
        }
        collected.reverse()

        let isAlt = term.isCurrentBufferAlternate
        let hasKitty = !term.keyboardEnhancementFlags.isEmpty
        let isMouseActive = term.mouseMode != .off
        let isHidden = term.isCursorHidden
        let tuiModesOff = !isAlt && !hasKitty && !isHidden && !isMouseActive
        let looksShellReturn = tuiModesOff
            && (collected.last.map { TerminalScreenActivityProbe.isShellPromptReturnLine($0.text) } ?? false)
        let cursorRow = term.buffer.y

        return TerminalScreenSnapshot(
            bottomLines: collected.map(\.text),
            cursorLineIndex: collected.firstIndex(where: { $0.row == cursorRow }),
            cursorColumn: max(0, term.buffer.x),
            isCursorHidden: isHidden,
            isAlternateScreen: isAlt,
            hasKittyKeyboardFlags: hasKitty,
            isMouseModeActive: isMouseActive,
            looksLikeIdleShellPromptAtCursor: looksShellReturn,
            looksLikeShellPromptReturnAtCursor: looksShellReturn,
            isSynchronizedOutputActive: false
        )
    }

    private func applyViewportHysteresisUpdate(_ update: TerminalActivityHysteresis.Update) {
        if let deadline = update.nextSettleDeadline {
            scheduleViewportSettle(until: deadline)
        } else {
            viewportSettleTask?.cancel()
            viewportSettleTask = nil
        }

        guard update.state != aiActivityState else { return }
        aiActivityState = update.state
        onPhaseOrActivityChanged?()

        if update.enteredWaitingApproval, case .aiWaitingApproval(let prompt) = update.state {
            MobileLifecycleCoordinator.shared.notifySessionEventIfNeeded(
                session: self,
                title: "AI 待拍板 · \(title)",
                body: prompt,
                isApprovalRequired: true
            )
        } else if update.completedTurnAfterBusy, case .idle = update.state {
            MobileLifecycleCoordinator.shared.notifySessionEventIfNeeded(
                session: self,
                title: "AI 任务已完成 · \(title)",
                body: "终端已回到交互就绪状态",
                isApprovalRequired: false
            )
        }
    }

    private func scheduleViewportSettle(until deadline: ContinuousClock.Instant) {
        viewportSettleTask?.cancel()
        viewportSettleTask = Task { @MainActor [weak self] in
            let now = ContinuousClock.now
            if now < deadline {
                do { try await Task.sleep(for: deadline - now) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            if let term = self.terminalView.terminal, term.isSynchronizedOutputActive {
                self.scheduleViewportSettle(until: ContinuousClock.now + .milliseconds(150))
                return
            }
            if let snapshot = self.captureViewportSnapshot(),
               let analysis = TerminalScreenActivityProbe.analyze(snapshot) {
                let update = self.viewportHysteresis.ingest(analysis, now: .now)
                self.applyViewportHysteresisUpdate(update)
            } else {
                let update = self.viewportHysteresis.settleIfDue(now: .now)
                self.applyViewportHysteresisUpdate(update)
            }
        }
    }
}

#if DEBUG
extension MobileTerminalSessionController {
    func setPreviewDimensionsAndPhase(phase: ConnectionPhase, cols: Int, rows: Int) {
        self.phase = phase
        self.currentCols = cols
        self.currentRows = rows
    }

    public func injectTestMeta(
        state: String,
        linkType: String? = nil,
        ptySessionID: String? = nil,
        resumed: Bool? = nil,
        receivedBytes: UInt64? = nil
    ) {
        _ = handleMeta(MobileTerminalMetaPayload(
            state: state,
            linkType: linkType,
            ptySessionId: ptySessionID,
            resumed: resumed,
            receivedBytes: receivedBytes,
            prompt: nil,
            exitCode: nil,
            error: nil
        ))
    }

    public static func makePreviewSession(
        title: String,
        subtitle: String = "deploy@prod-01:22",
        transport: MobileChannelTransport = .direct,
        phase: ConnectionPhase = .connected,
        cols: Int = 120,
        rows: Int = 40,
        sampleOutput: String? = nil
    ) -> MobileTerminalSessionController {
        let cfg = MobileBridgeSSHConfig(
            identifier: UUID().uuidString,
            host: title,
            port: 22,
            timeoutSeconds: 20,
            transport: transport,
            auth: MobileBridgeSSHAuth(method: "password", username: "deploy"),
            jump: nil,
            peerNodeId: transport == .meshPeer ? "node-preview" : nil
        )
        let ctrl = MobileTerminalSessionController(
            title: title,
            subtitle: subtitle,
            transport: transport,
            serverID: nil,
            peerNodeID: cfg.peerNodeId,
            sshConfig: cfg
        )
        ctrl.setPreviewDimensionsAndPhase(phase: phase, cols: cols, rows: rows)
        if let sampleOutput, !sampleOutput.isEmpty {
            ctrl.terminalView.feedText(sampleOutput)
        }
        return ctrl
    }
}
#endif

/// Deterministic UUIDv5 (SHA-1 OID namespace) matching server-alerts for non-UUID node IDs.
enum DeterministicNodeUUID {
    private static let oidNamespaceBytes: [UInt8] = [
        0x6b, 0xa7, 0xb8, 0x12, 0x9d, 0xad, 0x11, 0xd1,
        0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]

    static func uuid(forNodeID nodeID: String) -> UUID {
        if let direct = UUID(uuidString: nodeID) {
            return direct
        }
        var input = oidNamespaceBytes
        input.append(contentsOf: ("sshmon-node:" + nodeID).utf8)
        let digest = Array(Insecure.SHA1.hash(data: Data(input)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
