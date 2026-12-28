#if DEBUG
import Foundation

public final class FakePTYHandle: AirTTYPTYHandshake, @unchecked Sendable {
    private enum InputState {
        case active
        case awaitingReplacement
        case ended
    }

    private static let inputLimit = 64 * 1024

    public let sessionID: String
    public let ptySessionID: String?
    public let clientInstanceID = UUID().uuidString
    public let resumed: Bool
    public let replayFrom: UInt64
    public let replayUntil: UInt64
    public let shellGeneration: UInt64
    public let initialControl: AirTTYPTYControlState
    public let accessScope: AirTTYAttachAccessScope?
    public let output: AsyncStream<Data>
    public let inputEvents: AsyncStream<AirTTYPTYInputEvent>

    var orderedEvents: AsyncStream<AirTTYTerminalEvent> { buffer.stream() }
    var localFeedbackEvents: AsyncStream<AirTTYTerminalEvent> { feedback.stream() }
    var l1Metrics: AirTTYStreamBufferMetrics? { buffer.metrics() }

    private let buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>
    private let feedback = AirTTYInputFeedbackBuffer()
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _writtenData: [Data] = []
    private var _resizedSizes: [TerminalSize] = []
    private var pendingInput = Data()
    private var stagedAdoptedInput: Data?
    private var isQueueingInput = false
    private var writeAction: (@Sendable (Data) async -> Void)?
    private var resizeAction: (@Sendable (TerminalSize) async -> Void)?
    private var _isDetached = false
    private var _detachCount = 0
    private var _isClosed = false
    private var _closeRequestCount = 0
    private var _claimControlCount = 0
    private var closeTracker = AirTTYPTYCloseTracker()
    private var inputState = InputState.active
    private var currentControl: AirTTYPTYControlState
    private var currentShellGeneration: UInt64
    private var currentReplayLeg: UInt64 = 0
    private var currentArbitrationEpoch: UInt64 = 1
    private var hasObservedOtherController = false
    private var emittedOffset: UInt64
    private var replayActive: Bool
    private var scriptedDetachOffset: UInt64?
    private var _exitCode: Int32?
    private var exitErrors: [any Error] = []
    private var writeErrors: [any Error] = []
    private var resizeErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var writtenData: [Data] { lock.airttySync { _writtenData } }
    public var resizedSizes: [TerminalSize] { lock.airttySync { _resizedSizes } }
    public var isDetached: Bool { lock.airttySync { _isDetached } }
    public var detachCount: Int { lock.airttySync { _detachCount } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }
    public var closeRequestCount: Int { lock.airttySync { _closeRequestCount } }
    public var claimControlCount: Int { lock.airttySync { _claimControlCount } }

    public init(
        sessionID: String,
        ptySessionID: String? = nil,
        resumed: Bool = false,
        replayFrom: UInt64 = 0,
        replayUntil: UInt64? = nil,
        shellGeneration: UInt64 = 1,
        control: AirTTYPTYControlState = .init(role: .controller, writeMode: "exclusive"),
        accessScope: AirTTYAttachAccessScope? = .owner,
        route: AirTTYRoute,
        initialOutputs: [Data] = [],
        detachOffset: UInt64 = 0,
        exitCode: Int32? = 0,
        finishAfterInitial: Bool = false
    ) {
        let resolvedReplayUntil = max(replayFrom, replayUntil ?? replayFrom)
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.resumed = resumed
        self.replayFrom = replayFrom
        self.replayUntil = resolvedReplayUntil
        self.shellGeneration = shellGeneration
        var stampedControl = control
        stampedControl.arbitrationEpoch = 1
        self.initialControl = stampedControl
        self.accessScope = accessScope
        self.currentControl = stampedControl
        self.hasObservedOtherController = (stampedControl.role == .observer && stampedControl.hasActiveController)
        self.currentShellGeneration = shellGeneration
        self._route = route
        self._exitCode = exitCode
        self.emittedOffset = replayFrom > 0 ? replayFrom : detachOffset
        self.replayActive = resolvedReplayUntil > replayFrom
        let buffer = AirTTYStreamBuffer<AirTTYTerminalEvent>(
            maxEvents: AirTTYStreamBudget.l1MaxEvents,
            maxBytes: AirTTYStreamBudget.l1MaxBytes,
            byteCost: { $0.bufferedByteCost }
        )
        self.buffer = buffer
        self.output = buffer.stream { event in
            guard case .output(let segment) = event else { return nil }
            return segment.bytes
        }
        self.inputEvents = feedback.inputEventsStream()
        for chunk in initialOutputs { emitOutput(chunk) }
        if finishAfterInitial { buffer.finish() }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }

    public func emitOutput(_ data: Data) {
        let events: [AirTTYTerminalEvent] = lock.airttySync {
            guard !data.isEmpty else { return [] }
            var emitted: [AirTTYTerminalEvent] = []
            var cursor = data.startIndex
            while cursor < data.endIndex {
                if replayActive && emittedOffset < replayUntil {
                    let take = min(data.endIndex - cursor, Int(min(UInt64(Int.max), replayUntil - emittedOffset)))
                    let chunk = Data(data[cursor..<(cursor + take)])
                    let start = emittedOffset
                    emittedOffset += UInt64(take)
                    emitted.append(.output(.init(
                        bytes: chunk, kind: .replay, offsets: start..<emittedOffset,
                        shellGeneration: currentShellGeneration
                    )))
                    cursor += take
                    if emittedOffset >= replayUntil {
                        replayActive = false
                        emitted.append(.replayEnded(at: replayUntil))
                    }
                } else {
                    let chunk = Data(data[cursor..<data.endIndex])
                    let start = emittedOffset
                    emittedOffset += UInt64(chunk.count)
                    emitted.append(.output(.init(
                        bytes: chunk, kind: .live, offsets: start..<emittedOffset,
                        shellGeneration: currentShellGeneration
                    )))
                    cursor = data.endIndex
                }
            }
            return emitted
        }
        for event in events { _ = buffer.tryEnqueue(event) }
    }

    public func emitOutput(_ text: String) { emitOutput(Data(text.utf8)) }

    public func emitSyntheticOutput(_ data: Data, shellGeneration: UInt64? = nil) {
        let event: AirTTYTerminalEvent = lock.airttySync {
            let offset = emittedOffset
            return .output(.init(
                bytes: data, kind: .synthetic, offsets: offset..<offset,
                shellGeneration: shellGeneration ?? currentShellGeneration
            ))
        }
        _ = buffer.tryEnqueue(event)
    }

    public func emitEvent(_ event: AirTTYTerminalEvent) {
        lock.airttySync {
            switch event {
            case .output(let seg) where seg.kind != .synthetic:
                emittedOffset = max(emittedOffset, seg.offsets.upperBound)
            case .streamGap(let resumeAt):
                emittedOffset = max(emittedOffset, resumeAt)
            case .controlChanged(let state):
                if let epoch = state.arbitrationEpoch {
                    currentArbitrationEpoch = epoch
                } else if currentControl.role != state.role {
                    currentArbitrationEpoch &+= 1
                }
                currentControl = state
                if state.role == .observer && state.hasActiveController { hasObservedOtherController = true }
            case .replayLegChanged(let leg, _):
                currentReplayLeg = leg
            case .shellReplaced(let gen):
                currentShellGeneration = gen
                discardInput()
            default:
                break
            }
        }
        _ = buffer.tryEnqueue(event)
    }

    public func finishOutput() {
        _ = relinquishInput(toSameSession: false, finishStream: true)
        buffer.finish()
    }

    public func interruptTransport(_ error: AirTTYConnError) {
        lock.airttySync {
            exitErrors.append(error)
            if ptySessionID != nil && error.code == .daemonUnavailable {
                inputState = .awaitingReplacement
            } else {
                inputState = .ended
                discardInput()
                feedback.finish()
            }
        }
        buffer.finish()
    }

    public func emitInputEvent(_ event: AirTTYPTYInputEvent) { feedback.yield(.input(event)) }
    public func scriptDetachOffset(_ offset: UInt64) { lock.airttySync { scriptedDetachOffset = offset } }
    public func scriptExitCode(_ exitCode: Int32?) { lock.airttySync { _exitCode = exitCode } }
    public func scriptExitError(_ error: any Error) { lock.airttySync { exitErrors.append(error) } }
    public func scriptWriteError(_ error: any Error) { lock.airttySync { writeErrors.append(error) } }
    public func scriptResizeError(_ error: any Error) { lock.airttySync { resizeErrors.append(error) } }
    public func setWriteAction(_ action: @escaping @Sendable (Data) async -> Void) {
        lock.airttySync { writeAction = action }
    }
    public func setResizeAction(_ action: @escaping @Sendable (TerminalSize) async -> Void) {
        lock.airttySync { resizeAction = action }
    }

    public func write(_ data: Data) async throws {
        _ = try await write(data, canQueue: true, forGeneration: nil)
    }

    func discardInput(bytes: Int) { feedback.yield(.input(.discarded(bytes: bytes))) }

    func claimControl(_ claim: AirTTYControlClaim, size: TerminalSize) throws -> Bool {
        _ = try claim.payload(size)
        let snapshot = lock.airttySync {
            (active: inputState == .active && !_isClosed, generation: currentShellGeneration,
             replayLeg: currentReplayLeg, arbitrationEpoch: currentArbitrationEpoch,
             otherController: hasObservedOtherController)
        }
        guard snapshot.active else { return false }
        guard claim.matches(
            sessionID, clientInstanceID, snapshot.generation,
            replayLeg: snapshot.replayLeg, arbitrationEpoch: snapshot.arbitrationEpoch,
            hasObservedOtherController: snapshot.otherController
        ) else { return false }
        return lock.airttySync {
            let valid = inputState == .active && !_isClosed
                && currentShellGeneration == snapshot.generation
                && currentReplayLeg == snapshot.replayLeg
                && currentArbitrationEpoch == snapshot.arbitrationEpoch
                && (!claim.requireUncontrolled || !hasObservedOtherController)
            if valid { _claimControlCount += 1 }
            return valid
        }
    }

    func write(_ data: Data, canQueue: Bool, forGeneration: UInt64?) async throws -> Bool {
        guard !data.isEmpty else { return false }
        let (sent, action) = try lock.airttySync { () -> (Bool, (@Sendable (Data) async -> Void)?) in
            guard inputState != .ended, !_isClosed else { throw CancellationError() }
            guard forGeneration == nil || forGeneration == currentShellGeneration else {
                discardInput(bytes: data.count)
                return (false, nil)
            }
            guard currentControl.canWrite else {
                feedback.yield(.controlDenied(reason: "session write control is held by another attachment"))
                return (false, nil)
            }
            if inputState == .awaitingReplacement || isQueueingInput {
                if canQueue { queueInputLocked(data, notify: true) }
                return (false, nil)
            }
            _writtenData.append(data)
            if let error = airttyPopFirst(&writeErrors) { throw error }
            return (true, writeAction)
        }
        await action?(data)
        return sent
    }

    func applyPhase(_ phase: AirTTYSessionPhase) {
        lock.airttySync {
            guard inputState == .active else { return }
            switch phase {
            case .connecting, .reconnecting:
                isQueueingInput = true
            case .connected:
                isQueueingInput = false
                discardInput()
            case .failed, .closed:
                break
            }
        }
    }

    func stageAdoptedInput(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.airttySync { stagedAdoptedInput = data }
    }

    func releaseAdoptedInput() async -> (events: [AirTTYPTYInputEvent], error: (any Error)?) {
        let staged: Data? = lock.airttySync {
            defer { stagedAdoptedInput = nil }
            return stagedAdoptedInput
        }
        guard let staged, !staged.isEmpty else { return ([], nil) }
        let outcome = lock.airttySync { () -> Result<AirTTYPTYInputEvent, any Error> in
            guard currentControl.canWrite else { return .success(.discarded(bytes: staged.count)) }
            guard inputState != .ended, !_isClosed else { return .success(.discarded(bytes: staged.count)) }
            if inputState == .awaitingReplacement || isQueueingInput {
                queueInputLocked(staged, notify: false)
                return .success(.queued(totalBytes: pendingInput.count))
            }
            _writtenData.append(staged)
            if let error = airttyPopFirst(&writeErrors) { return .failure(error) }
            return .success(.flushed(bytes: staged.count))
        }
        switch outcome {
        case .success(let event):
            return ([event], nil)
        case .failure(let error):
            return ([.discarded(bytes: staged.count)], error)
        }
    }

    func cancelAdoptedInput() async {
        lock.airttySync { stagedAdoptedInput = nil }
    }

    func relinquishInput(toSameSession: Bool, finishStream: Bool = false) -> Data {
        lock.airttySync {
            inputState = .ended
            if !toSameSession {
                discardInput()
                feedback.finish()
            } else if finishStream {
                feedback.finish()
            }
            let input = pendingInput
            pendingInput = Data()
            return input
        }
    }

    func finishInputTransfer(bytes: Int, sent: Bool) {
        if bytes > 0 {
            feedback.yield(.input(sent ? .flushed(bytes: bytes) : .discarded(bytes: bytes)))
        }
        feedback.finish()
    }

    private func queueInputLocked(_ data: Data, notify: Bool) {
        let available = Self.inputLimit - pendingInput.count
        if available > 0 {
            pendingInput.append(data.prefix(available))
            if notify { feedback.yield(.input(.queued(totalBytes: pendingInput.count))) }
        }
        if data.count > available, notify {
            feedback.yield(.input(.queueFull(rejectedBytes: data.count - available)))
        }
    }

    private func discardInput() {
        guard !pendingInput.isEmpty else { return }
        feedback.yield(.input(.discarded(bytes: pendingInput.count)))
        pendingInput.removeAll(keepingCapacity: true)
    }

    public func resize(_ size: TerminalSize) async throws {
        let action: (@Sendable (TerminalSize) async -> Void)? = try lock.airttySync {
            _resizedSizes.append(size)
            if let error = airttyPopFirst(&resizeErrors) { throw error }
            return resizeAction
        }
        await action?(size)
    }

    func resize(_ size: TerminalSize, token: TerminalWriteToken) async throws -> Bool {
        let initial = lock.airttySync {
            let controllerEpochOK: Bool = if let requiredEpoch = token.requiredControllerArbitrationEpoch {
                currentControl.role == .controller && currentArbitrationEpoch == requiredEpoch
            } else { true }
            return (
                eligible: inputState == .active && !_isClosed && currentControl.canWrite && controllerEpochOK
                    && token.handleID == clientInstanceID
                    && token.replayLeg == currentReplayLeg
                    && (token.generation == nil || token.generation == currentShellGeneration),
                generation: currentShellGeneration,
                replayLeg: currentReplayLeg,
                arbitrationEpoch: currentArbitrationEpoch
            )
        }
        guard initial.eligible, token.isCurrent() else { return false }
        let (accepted, action) = try lock.airttySync { () -> (Bool, (@Sendable (TerminalSize) async -> Void)?) in
            if let requiredEpoch = token.requiredControllerArbitrationEpoch {
                guard currentControl.role == .controller, currentArbitrationEpoch == requiredEpoch else { return (false, nil) }
            }
            guard inputState == .active, !_isClosed, currentControl.canWrite,
                  token.handleID == clientInstanceID,
                  currentReplayLeg == initial.replayLeg,
                  currentShellGeneration == initial.generation,
                  currentArbitrationEpoch == initial.arbitrationEpoch else { return (false, nil) }
            _resizedSizes.append(size)
            if let error = airttyPopFirst(&resizeErrors) { throw error }
            return (true, resizeAction)
        }
        if accepted { await action?(size) }
        return accepted
    }

    func detachForTermination() async { _ = detach(preservePending: false) }
    public func detach() async -> UInt64 { detach(preservePending: true) }

    private func detach(preservePending: Bool) -> UInt64 {
        let offset = lock.airttySync { () -> UInt64 in
            _isDetached = true
            _detachCount += 1
            if !preservePending {
                inputState = .ended
                if let staged = stagedAdoptedInput {
                    feedback.yield(.input(.discarded(bytes: staged.count)))
                    stagedAdoptedInput = nil
                }
                discardInput()
                feedback.finish()
            } else if ptySessionID != nil && inputState == .active {
                inputState = .awaitingReplacement
            }
            return scriptedDetachOffset ?? emittedOffset
        }
        buffer.finish()
        return offset
    }

    public func waitExit() async throws -> Int32? {
        try lock.airttySync {
            if let error = airttyPopFirst(&exitErrors) { throw error }
            return _isDetached ? nil : _exitCode
        }
    }

    var latestControlState: AirTTYPTYControlState { get async { lock.airttySync { currentControl } } }

    func hasAcceptedHostCloseVerdict(for requestID: String) async -> Bool {
        lock.airttySync { closeTracker.hasAcceptedVerdict(for: requestID) }
    }

    func requestHostClose() async -> AirTTYHostCloseSendResult {
        let decision: (action: AirTTYHostCloseSendResult, denied: Bool, shouldClose: Bool) = lock.airttySync {
            guard !_isClosed, inputState != .ended else { return (.stopped, false, false) }
            switch closeTracker.begin() {
            case .alreadyPending(let existing):
                return (.alreadyPending(requestID: existing), false, false)
            case .start(let requestID):
                _closeRequestCount += 1
                if currentControl.role != .controller {
                    _ = closeTracker.resolveDenied(requestID: requestID)
                    return (.sent(requestID: requestID), true, false)
                }
                // Only PTYFrameExit is a verdict. Bare EOF and read failures leave
                // the request pending, just like the wire reader in AirTTYPTYActivity.
                if _exitCode != nil && exitErrors.isEmpty { closeTracker.markHostExitAccepted() }
                return (.sent(requestID: requestID), false, true)
            }
        }
        if decision.denied {
            _ = buffer.tryEnqueue(.controlDenied(
                reason: "only the active controller can close this session; claim control first or detach",
                kind: .close
            ))
        } else if decision.shouldClose {
            await close()
        }
        return decision.action
    }

    func noteTransportWriteFailure(_ error: AirTTYConnError) async {
        let shouldInterrupt: Bool = lock.airttySync { inputState != .ended }
        if shouldInterrupt {
            interruptTransport(error)
        }
    }

    func abortTransport() async {
        lock.airttySync {
            inputState = .ended
            stagedAdoptedInput = nil
            discardInput()
        }
        feedback.finish()
        buffer.abort()
    }

    public func close() async {
        lock.airttySync { _isClosed = true }
        finishOutput()
    }
}
#endif
