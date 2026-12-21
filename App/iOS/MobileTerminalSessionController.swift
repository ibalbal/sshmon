import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

@Observable
@MainActor
public final class MobileTerminalSessionController: Identifiable {
    public enum ConnectionPhase: Equatable {
        case connecting
        case reconnecting(Date)
        case daemonRestarting(Date)
        case connected
        case exited(Int?)
        case failed(String)
    }

    private enum Input: Sendable {
        case bytes(TerminalAdmittedInput)
        case review(TerminalAdmittedInput, sessionID: String, CheckedContinuation<Bool, Never>)
        case size(TerminalSize)
    }

    public let id: UUID = UUID()
    public var title: String
    public let subtitle: String
    public let serverID: UUID?
    public let target: AirTTYConnectionTarget
    public var peerNodeID: String? { target.peerNodeID }
    @ObservationIgnored let credentialSource: (any AirTTYCredentialSource)?

    /// Persistent `MobileTerminalView` owned by the session so switching tabs/splits never recreates the emulator view.
    @ObservationIgnored public let terminalView: MobileTerminalView
    public var attachedTerminalView: MobileTerminalView? { terminalView }

    public internal(set) var phase: ConnectionPhase = .connecting
    public var dynamicTitle: String = ""
    public var isScrollLocked: Bool = false
    public var scrolledLinesFromBottom: Int = 0
    public var isCtrlActive: Bool = false
    public var currentCols: Int = 80
    public var currentRows: Int = 24
    public internal(set) var fontSize: CGFloat = MobileTerminalAppearancePolicy.defaultBaseFontSize
    public internal(set) var temporaryFontSizeOffset: CGFloat = 0
    public internal(set) var dynamicTypeSize: DynamicTypeSize = .large
    public internal(set) var resolvedTerminalThemeID: String = "adaptive"
    public internal(set) var fontHUDRevision: UInt64 = 0
    public internal(set) var fontBoundaryHitCount: UInt64 = 0
    public var pendingMultilinePaste: PendingMultilinePasteItem?
    public private(set) var queuedInputBytes = 0
    public private(set) var connectionNotice: String?
    private(set) var connectionFailure: AirTTYConnError?
    private(set) var streamDenial: AirTTYConnError?
    private(set) var inputNotice: AirTTYPTYInputEvent?
    private(set) var discardedInput: AirTTYPTYInputEvent?
    public private(set) var persistenceError: String?
    public internal(set) var ptySessionID = ""
    public internal(set) var isResumedPersistentPTY = false
    var sessionSnapshot: AirTTYSessionSnapshot?

    // MARK: - AI CLI Activity, Search, Snapshot & Drawer Triggers
    public internal(set) var aiActivityState: TerminalViewportActivityState = .idle
    public internal(set) var detectedLocalhostPort: Int?
    public var isSearchBarVisible: Bool = false
    public var isShowingSnapshotSheet: Bool = false
    public var isShowingSnippetsSheet: Bool = false
    public var pendingParameterSnippet: TerminalSnippet?
    public var isShowingSFTPSheet: Bool = false
    public var requestedSFTPInitialPath: String?
    public var isShowingPortForwardSheet: Bool = false
    public var requestedPortForwardPort: Int?
    public var shareCollabID: String?
    public var shareCollabPolicy: ShareCollabPolicy?
    public var isPTYInputLocked: Bool {
        if connectionFailure?.code == .policyDenied { return true }
        guard let sid = shareCollabID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else { return false }
        return !(shareCollabPolicy?.effectiveAllowsPTYInput ?? false)
    }

    @ObservationIgnored var viewportHysteresis = TerminalActivityHysteresis()
    @ObservationIgnored var viewportSettleTask: Task<Void, Never>?

    @ObservationIgnored public var onShortcutAction: (@MainActor (MobileTerminalShortcutAction) -> Void)?
    @ObservationIgnored public var onBroadcastInputData: (@MainActor (MobileTerminalSessionController, Data) -> Void)?
    @ObservationIgnored public var onPhaseOrActivityChanged: (@MainActor () -> Void)?

    var routeSource: AirTTYRouteBadgeSource {
        switch phase {
        case .reconnecting(let since):
            return .session(sessionSnapshot, reconnectingSince: since)
        case .exited, .failed:
            return .session(.init(state: .closed()))
        case .connecting, .daemonRestarting, .connected:
            return .session(sessionSnapshot)
        }
    }

    var routeSummary: String? {
        routeSource.summary(languageCode: Locale.current.identifier)
    }

    public var hasLiveOrConnectingTransport: Bool {
        switch phase {
        case .connecting, .connected, .reconnecting, .daemonRestarting: return true
        case .exited, .failed: return false
        }
    }

    var canReconnect: Bool { connectionFailure?.code != .policyDenied }

    @ObservationIgnored private let delegateBridge = SessionViewDelegateBridge()
    @ObservationIgnored public internal(set) var appearanceStore: TerminalAppearanceStore?
    @ObservationIgnored private var isolatedAppearanceHandle: MobileIsolatedTerminalAppearanceStore?
    @ObservationIgnored var appearanceObservationGeneration: UInt64 = 0
    @ObservationIgnored var lastAppliedColorSchemeIsDark: Bool = true
    @ObservationIgnored var lastAppliedStoreCursorStyle: TerminalCursorStyle?
    @ObservationIgnored private var attachment: AirTTYTerminalAttachment?
    @ObservationIgnored private var attachedSessionID: String?
    @ObservationIgnored private var admission = TerminalSessionInputAdmission()
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var outputCoalescer: TerminalOutputCoalescer?
    @ObservationIgnored private var inputs: AsyncStream<Input>.Continuation?
    @ObservationIgnored private var workspaceID: String?

    public init(
        title: String,
        subtitle: String,
        serverID: UUID? = nil,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        appearanceStore: TerminalAppearanceStore? = nil,
        isolatedAppearanceHandle: MobileIsolatedTerminalAppearanceStore? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.serverID = serverID
        self.target = target
        self.credentialSource = credentialSource
        self.isolatedAppearanceHandle = isolatedAppearanceHandle

        let initialSize = appearanceStore.map {
            MobileTerminalAppearancePolicy.effectiveDisplayFontSize(
                baseSize: MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: $0),
                dynamicTypeSize: .large
            )
        } ?? MobileTerminalAppearancePolicy.defaultBaseFontSize
        self.fontSize = initialSize
        let view = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.setFontSize(initialSize)
        self.terminalView = view
        self.delegateBridge.owner = self
        view.mobileDelegate = self.delegateBridge
        syncToolbarSnippets()
        if let appearanceStore { bindAppearanceStore(appearanceStore) }
    }

    public func sendCommandText(_ text: String, executeImmediately: Bool) {
        guard !isPTYInputLocked else { return }
        let payload = executeImmediately ? (text + "\r") : text
        terminalView.sendBytes(Array(payload.utf8))
    }

    public func bindAppearanceStore(_ store: TerminalAppearanceStore) {
        if appearanceStore === store {
            syncAppearanceFromStore(emitHUDOnFontChange: false)
            return
        }
        appearanceStore = store
        appearanceObservationGeneration &+= 1
        observeAppearanceStore(generation: appearanceObservationGeneration)
        syncAppearanceFromStore(emitHUDOnFontChange: false)
    }

    public func adjustTerminalFontSize(by delta: CGFloat) {
        guard delta.isFinite, delta != 0 else { return }
        let baseline = currentBaselineDisplayFontSize
        let next = MobileTerminalAppearancePolicy.clampDisplayFontSize(
            fontSize + delta, minSize: terminalView.minFontSize, maxSize: terminalView.maxFontSize
        )
        temporaryFontSizeOffset = MobileTerminalAppearancePolicy.quantizeHalfPoint(next - baseline)
        applyDisplayFontSize(next, emitHUD: true, forceHUD: true, checkBoundary: true)
    }

    public func resetTerminalFontSize() {
        temporaryFontSizeOffset = 0
        applyDisplayFontSize(expectedDisplayFontSize, emitHUD: true, forceHUD: true, checkBoundary: false)
    }

    deinit {
        appearanceObservationGeneration &+= 1
        eventTask?.cancel()
        stateTask?.cancel()
        outputCoalescer?.invalidate()
        inputs?.finish()
        if let attachment { Task { await attachment.close() } }
    }

    public func start() {
        start(resuming: nil, source: .foreground)
    }

    func start(resuming record: PersistentPTYSessionRecord?, source: AirTTYPromptPresenter.Source) {
        guard attachment == nil else { return }
        ptySessionID = record?.ptySessionID ?? ""
        workspaceID = record?.workspaceID
        isResumedPersistentPTY = false
        sessionSnapshot = nil
        queuedInputBytes = 0
        inputNotice = nil
        discardedInput = nil
        connectionFailure = nil
        streamDenial = nil
        connectionNotice = nil
        persistenceError = nil
        setPhase(.connecting)

        let service: ConnectionClient
        do {
            service = try MobileBridgeClient.connectionClient()
        } catch {
            setPhase(.failed(error.localizedDescription))
            return
        }
        let requestContext = AirTTYConnectionRequestContext(source: source, owner: id)
        let intent: AirTTYTerminalOpenIntent = record.map {
            .restore(.init(ptySessionID: $0.ptySessionID, resumeOffset: 0))
        } ?? .new
        let attachment = AirTTYTerminalAttachment(
            service: service, target: target, size: .init(cols: currentCols, rows: currentRows),
            term: "xterm-256color",
            credentialSource: credentialSource,
            requestContext: requestContext
        )
        self.attachment = attachment
        self.inputs = Self.bindInput(to: attachment, session: self)

        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: 65_536, timeSliceNanoseconds: TerminalOutputCoalescer.defaultTimeSliceNanoseconds,
            highWaterBytes: 1_048_576, deliveryQueue: .main
        )
        outputCoalescer = coalescer
        coalescer.setBatchHandler { [weak self] batch in
            MainActor.assumeIsolated {
                guard let self, self.attachment === attachment else { return }
                self.terminalView.feed(Data(batch))
            }
        }
        eventTask = Task.detached(priority: .userInitiated) { [weak self] in
            defer { coalescer.invalidate() }
            await attachment.start(intent)
            for await event in attachment.events {
                guard !Task.isCancelled else { return }
                switch event {
                case .output(let segment):
                    coalescer.enqueue(segment.bytes)
                case .streamGap, .replayEnded, .routeChanged,
                     .controlDenied, .reconnecting, .reconnected:
                    break // P2-05/06 接入
                case .attached, .controlChanged, .shellReplaced, .daemonRestarting, .reconnectFailed, .input, .ended:
                    let rendered = await MainActor.run { [weak self] in
                        guard let self, self.attachment === attachment else { return false }
                        coalescer.flushSynchronously()
                        self.render(event, events: service.events, requestContext: requestContext)
                        return true
                    }
                    if !rendered { return }
                }
            }
        }
    }

    private static func bindInput(
        to attachment: AirTTYTerminalAttachment, session: MobileTerminalSessionController
    ) -> AsyncStream<Input>.Continuation {
        let (stream, inputs) = AsyncStream<Input>.makeStream()
        Task { [weak session] in
            for await input in stream {
                switch input {
                case .bytes(let input):
                    guard let session, session.attachment === attachment, !session.isPTYInputLocked else { continue }
                    _ = try? await input.submit(to: attachment)
                case .size(let size): await attachment.resize(size)
                case .review(let input, let sessionID, let completion):
                    guard let session, session.attachment === attachment, !session.isPTYInputLocked else {
                        completion.resume(returning: false)
                        continue
                    }
                    do {
                        let sent = try await input.submit(to: attachment)
                        let stayedConnected = session.phase == .connected && session.attachedSessionID == sessionID
                        completion.resume(returning: sent && stayedConnected && !session.isPTYInputLocked)
                    } catch {
                        if session.attachedSessionID == sessionID {
                            session.connectionNotice = error.localizedDescription
                        }
                        completion.resume(returning: false)
                    }
                }
            }
        }
        return inputs
    }

    private func render(
        _ event: AirTTYTerminalEvent, events: ConnectionEventStore, requestContext: AirTTYConnectionRequestContext
    ) {
        admission.observe(event)
        switch event {
        case .attached(let info):
            let previousPTY = ptySessionID
            ptySessionID = info.ptySessionID ?? ""
            attachedSessionID = info.sessionID
            isResumedPersistentPTY = info.resumed
            sessionSnapshot = nil
            if info.replacedSession {
                terminalView.resetModesPreservingHistory()
                connectionNotice = String(localized: "原会话已结束，已打开新会话")
                removePersistedRecord(previousPTY)
            }
            savePersistedRecord()
            setPhase(.connected)
            observeSession(info.sessionID, events: events)
        case .daemonRestarting:
            stateTask?.cancel()
            stateTask = nil
            sessionSnapshot = nil
            setPhase(.daemonRestarting(Date()))
        case .reconnectFailed(let error):
            connectionNotice = error.localizedDescription
        case .input(let notice):
            inputNotice = notice
            switch notice {
            case .queued(let totalBytes): queuedInputBytes = totalBytes
            case .flushed: queuedInputBytes = 0
            case .discarded:
                queuedInputBytes = 0
                discardedInput = notice
            case .queueFull: break
            }
        case .ended(let exitCode, let error):
            connectionFailure = error
            if let error, attachedSessionID == nil, requestContext.source == .foreground {
                AirTTYConnectionPresentation.shared.reportOpenFailure(
                    error, host: title, username: target.username, owner: id
                )
            } else if let error, error.code == .policyDenied {
                streamDenial = error
            }
            forgetAttachment()
            terminalView.resetModesPreservingHistory()
            removePersistedRecord(ptySessionID)
            ptySessionID = ""
            if let error {
                setPhase(.failed(error.localizedDescription))
            } else {
                setPhase(.exited(exitCode.map(Int.init)))
            }
        case .shellReplaced, .output:
            break
        case .streamGap, .replayEnded, .routeChanged, .controlChanged, .controlDenied, .reconnecting, .reconnected:
            break // P2-05/06 接入
        }
    }

    private func observeSession(_ id: String, events: ConnectionEventStore) {
        stateTask?.cancel()
        stateTask = Task { [weak self] in
            for await snapshot in await events.session(id) {
                guard !Task.isCancelled, let self, self.attachedSessionID == id else { return }
                let previous = self.sessionSnapshot
                self.sessionSnapshot = snapshot
                if previous?.route != snapshot?.route { self.onPhaseOrActivityChanged?() }
                guard let snapshot else { continue }
                switch snapshot.state.phase {
                case .reconnecting:
                    if case .reconnecting = self.phase { continue }
                    self.setPhase(.reconnecting(Date()))
                // A route can arrive before the first state event. Only a real
                // connected → connecting transition starts the recovery UI.
                case .connecting where previous?.state.phase == .connected && self.phase == .connected:
                    self.setPhase(.reconnecting(Date()))
                case .connected:
                    self.setPhase(.connected)
                case .connecting, .failed, .closed:
                    // The attachment delivers the stream's terminal result.
                    break
                }
            }
        }
    }

    private func setPhase(_ phase: ConnectionPhase) {
        guard self.phase != phase else { return }
        self.phase = phase
        onPhaseOrActivityChanged?()
    }

    func writeReviewInput(_ data: Data) async -> Bool {
        guard phase == .connected, !isPTYInputLocked, let attachedSessionID, let inputs,
              let input = admission.admit(data, forSessionID: attachedSessionID) else { return false }
        return await withCheckedContinuation { completion in
            let result = inputs.yield(.review(input, sessionID: attachedSessionID, completion))
            if case .terminated = result { completion.resume(returning: false) }
        }
    }

    public func sendData(_ data: Data) {
        guard !isPTYInputLocked, !data.isEmpty, let input = admission.admit(data) else { return }
        inputs?.yield(.bytes(input))
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        currentCols = cols
        currentRows = rows
        inputs?.yield(.size(.init(cols: cols, rows: rows)))
    }

    public func reconnect() {
        guard canReconnect else { return }
        if let attachment {
            Task { await attachment.reconnectNow() }
        } else {
            start()
        }
    }

    public func stop() {
        let attachment = self.attachment
        eventTask?.cancel()
        forgetAttachment()
        viewportSettleTask?.cancel()
        viewportSettleTask = nil
        removePersistedRecord(ptySessionID)
        if let attachment { Task { await attachment.close() } }
    }

    private func forgetAttachment() {
        attachment = nil
        attachedSessionID = nil
        admission = TerminalSessionInputAdmission()
        sessionSnapshot = nil
        eventTask = nil
        stateTask?.cancel()
        stateTask = nil
        outputCoalescer?.invalidate()
        outputCoalescer = nil
        inputs?.finish()
        inputs = nil
        queuedInputBytes = 0
    }

    private func savePersistedRecord() {
        guard !ptySessionID.isEmpty, let peerNodeID = target.persistentPeerID else { return }
        let record = PersistentPTYSessionRecord(
            sessionID: id, ptySessionID: ptySessionID, hostID: serverID, nodeID: peerNodeID,
            workspaceID: workspaceID, title: dynamicTitle.isEmpty ? title : dynamicTitle, subtitle: subtitle
        )
        do {
            try PersistentPTYSessionStore.shared.upsert(record)
        } catch {
            persistenceError = String(localized: "无法保存会话记录：\(error.localizedDescription)")
        }
    }

    private func removePersistedRecord(_ id: String) {
        guard !id.isEmpty else { return }
        do {
            try PersistentPTYSessionStore.shared.remove(ptySessionID: id)
        } catch {
            persistenceError = String(localized: "无法移除会话记录：\(error.localizedDescription)")
        }
    }
}
