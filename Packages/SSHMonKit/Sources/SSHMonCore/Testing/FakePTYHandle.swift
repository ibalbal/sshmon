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
    public let shellGeneration: UInt64
    public let output: AsyncStream<Data>
    public let inputEvents: AsyncStream<AirTTYPTYInputEvent>

    private let continuation: AsyncStream<Data>.Continuation
    private let inputContinuation: AsyncStream<AirTTYPTYInputEvent>.Continuation
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _writtenData: [Data] = []
    private var _resizedSizes: [TerminalSize] = []
    private var pendingInput = Data()
    private var isQueueingInput = false
    private var writeAction: (@Sendable (Data) async -> Void)?
    private var _isDetached = false
    private var _detachCount = 0
    private var _isClosed = false
    private var inputState = InputState.active
    private var emittedOffset: UInt64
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

    public init(
        sessionID: String,
        ptySessionID: String? = nil,
        resumed: Bool = false,
        shellGeneration: UInt64 = 1,
        route: AirTTYRoute,
        initialOutputs: [Data] = [],
        detachOffset: UInt64 = 0,
        exitCode: Int32? = 0,
        finishAfterInitial: Bool = false
    ) {
        self.sessionID = sessionID; self.ptySessionID = ptySessionID; self.resumed = resumed
        self.shellGeneration = shellGeneration
        self._route = route; self._exitCode = exitCode
        self.emittedOffset = detachOffset + initialOutputs.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.output = stream; self.continuation = cont
        (inputEvents, inputContinuation) = AsyncStream.makeStream(of: AirTTYPTYInputEvent.self)
        for chunk in initialOutputs { cont.yield(chunk) }
        if finishAfterInitial { cont.finish() }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func emitOutput(_ data: Data) { lock.airttySync { emittedOffset += UInt64(data.count) }; continuation.yield(data) }
    public func emitOutput(_ text: String) { emitOutput(Data(text.utf8)) }
    public func finishOutput() {
        _ = relinquishInput(toSameSession: false)
        continuation.finish()
    }
    public func interruptTransport(_ error: AirTTYConnError) {
        lock.airttySync {
            exitErrors.append(error)
            if ptySessionID != nil && error.code == .daemonUnavailable {
                inputState = .awaitingReplacement
            } else {
                inputState = .ended
                discardInput()
                inputContinuation.finish()
            }
        }
        continuation.finish()
    }
    public func emitInputEvent(_ event: AirTTYPTYInputEvent) { inputContinuation.yield(event) }
    public func scriptDetachOffset(_ offset: UInt64) { lock.airttySync { scriptedDetachOffset = offset } }
    public func scriptExitCode(_ exitCode: Int32?) { lock.airttySync { _exitCode = exitCode } }
    public func scriptExitError(_ error: any Error) { lock.airttySync { exitErrors.append(error) } }
    public func scriptWriteError(_ error: any Error) { lock.airttySync { writeErrors.append(error) } }
    public func scriptResizeError(_ error: any Error) { lock.airttySync { resizeErrors.append(error) } }
    public func setWriteAction(_ action: @escaping @Sendable (Data) async -> Void) {
        lock.airttySync { writeAction = action }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let action = try lock.airttySync { () -> (@Sendable (Data) async -> Void)? in
            guard inputState != .ended, !_isClosed else { throw CancellationError() }
            if inputState == .awaitingReplacement || isQueueingInput {
                let available = Self.inputLimit - pendingInput.count
                if available > 0 {
                    pendingInput.append(data.prefix(available))
                    inputContinuation.yield(.queued(totalBytes: pendingInput.count))
                }
                if data.count > available {
                    inputContinuation.yield(.queueFull(rejectedBytes: data.count - available))
                }
                return nil
            }
            _writtenData.append(data)
            if let error = airttyPopFirst(&writeErrors) { throw error }
            return writeAction
        }
        await action?(data)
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

    func relinquishInput(toSameSession: Bool) -> Data {
        lock.airttySync {
            inputState = .ended
            if !toSameSession {
                discardInput()
                inputContinuation.finish()
            }
            let input = pendingInput
            pendingInput = Data()
            return input
        }
    }

    func finishInputTransfer(bytes: Int, sent: Bool) {
        if bytes > 0 {
            inputContinuation.yield(sent ? .flushed(bytes: bytes) : .discarded(bytes: bytes))
        }
        inputContinuation.finish()
    }

    private func discardInput() {
        guard !pendingInput.isEmpty else { return }
        inputContinuation.yield(.discarded(bytes: pendingInput.count))
        pendingInput.removeAll(keepingCapacity: true)
    }
    public func resize(_ size: TerminalSize) async throws {
        try lock.airttySync { _resizedSizes.append(size); if let e = airttyPopFirst(&resizeErrors) { throw e } }
    }
    public func detach() async -> UInt64 {
        let offset = lock.airttySync { () -> UInt64 in
            _isDetached = true; _detachCount += 1
            if ptySessionID != nil && inputState == .active {
                inputState = .awaitingReplacement
            }
            return scriptedDetachOffset ?? emittedOffset
        }
        continuation.finish()
        return offset
    }
    public func waitExit() async throws -> Int32? {
        try lock.airttySync {
            if let error = airttyPopFirst(&exitErrors) { throw error }
            return _isDetached ? nil : _exitCode
        }
    }
    public func close() async {
        lock.airttySync { _isClosed = true }
        finishOutput()
    }
}
#endif
