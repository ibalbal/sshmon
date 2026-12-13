import Foundation
import os

enum AirTTYPTYFrame {
    static let data: UInt8 = 1
    static let resize: UInt8 = 2
    static let exit: UInt8 = 3
    static let close: UInt8 = 4
    static let ping: UInt8 = 5
    static let pong: UInt8 = 6
    static let control: UInt8 = 8
    static let detach = AirTTYConnectionWireConstants.ptyFrameDetach
}

final class AirTTYClientPTY: AirTTYPTYHandshake {
    private struct Exit: Decodable { let exitCode: Int32 }
    private enum ConsumerView: Sendable {
        case unclaimed
        case ordered(AsyncStream<AirTTYTerminalEvent>)
        case rawBytes(AsyncStream<Data>)
    }

    private enum FeedbackView: Sendable {
        case unclaimed
        case terminal(AsyncStream<AirTTYTerminalEvent>)
        case inputOnly(AsyncStream<AirTTYPTYInputEvent>)
    }

    private static let closeWriteDeadline: Duration = .milliseconds(250)

    let sessionID: String
    let clientInstanceID = UUID().uuidString
    let ptySessionID: String?
    let resumed: Bool
    let replayFrom: UInt64
    let replayUntil: UInt64
    let shellGeneration: UInt64
    let initialControl: AirTTYPTYControlState
    let accessScope: AirTTYAttachAccessScope?
    let route: AirTTYRoute

    private let wire: AirTTYHTTPResponse
    private let buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>
    private let feedback: AirTTYInputFeedbackBuffer
    private let consumerView = OSAllocatedUnfairLock(initialState: ConsumerView.unclaimed)
    private let feedbackView = OSAllocatedUnfairLock(initialState: FeedbackView.unclaimed)
    let activity: AirTTYPTYActivity
    private let outputTask: Task<Int32?, any Error>
    private let stateTask: Task<Void, Never>

    var l1Metrics: AirTTYStreamBufferMetrics? { buffer.metrics() }
    var feedbackPeakBufferedCount: Int { feedback.peakBufferedCount }

    /// Ordered L1 event stream; mutually exclusive with lazy `PTYHandle.output`.
    var orderedEvents: AsyncStream<AirTTYTerminalEvent> {
        consumerView.withLock { view in
            switch view {
            case .unclaimed:
                let stream = buffer.stream()
                view = .ordered(stream)
                return stream
            case .ordered(let stream):
                return stream
            case .rawBytes:
                return AsyncStream { $0.finish() }
            }
        }
    }

    /// Lazy P1 raw byte projection of the same L1 buffer; mutually exclusive with `orderedEvents`.
    var output: AsyncStream<Data> {
        consumerView.withLock { view in
            switch view {
            case .unclaimed:
                let stream: AsyncStream<Data> = buffer.stream { event -> Data? in
                    guard case .output(let segment) = event else { return nil }
                    return segment.bytes
                }
                view = .rawBytes(stream)
                return stream
            case .rawBytes(let stream):
                return stream
            case .ordered:
                return AsyncStream { $0.finish() }
            }
        }
    }

    /// Bounded local feedback stream for `AirTTYTerminalAttachment` (`.input` + local `.controlDenied`).
    var localFeedbackEvents: AsyncStream<AirTTYTerminalEvent> {
        feedbackView.withLock { view in
            switch view {
            case .unclaimed:
                let stream = feedback.stream()
                view = .terminal(stream)
                return stream
            case .terminal(let stream):
                return stream
            case .inputOnly:
                return AsyncStream { $0.finish() }
            }
        }
    }

    /// Bounded P1 input-event projection of the same local feedback buffer; mutually exclusive with `localFeedbackEvents`.
    var inputEvents: AsyncStream<AirTTYPTYInputEvent> {
        feedbackView.withLock { view in
            switch view {
            case .unclaimed:
                let stream = feedback.inputEventsStream()
                view = .inputOnly(stream)
                return stream
            case .inputOnly(let stream):
                return stream
            case .terminal:
                return AsyncStream { $0.finish() }
            }
        }
    }

    init(
        wire: AirTTYHTTPResponse,
        ticket: AirTTYTicketResponse,
        session: AirTTYPTYSessionControlMessage,
        route: AirTTYRoute,
        events: ConnectionEventStore,
        negotiator: AirTTYControlNegotiator,
        deliveryMode: AirTTYPTYDeliveryMode = .directP1,
        readHooks: AirTTYPTYReadHooks? = nil
    ) throws {
        self.wire = wire
        let sessionID = ticket.sessionID
        self.sessionID = sessionID
        ptySessionID = session.ptySessionId
        resumed = session.resumed
        replayFrom = session.replayFrom
        replayUntil = session.replayUntil
        shellGeneration = session.shellGeneration
        initialControl = session.control
        accessScope = session.accessScope
        self.route = route
        let buffer = AirTTYStreamBuffer<AirTTYTerminalEvent>(
            maxEvents: AirTTYStreamBudget.l1MaxEvents,
            maxBytes: AirTTYStreamBudget.l1MaxBytes,
            maxSingleEventBytes: AirTTYStreamBudget.maxSingleEventBytes,
            byteCost: { try $0.validatedBufferedByteCost() },
            hooks: readHooks?.l1BufferHooks
        )
        self.buffer = buffer
        let feedback = AirTTYInputFeedbackBuffer()
        self.feedback = feedback
        let activity = try AirTTYPTYActivity(
            wire: wire,
            clientInstanceID: clientInstanceID,
            sessionID: sessionID,
            events: events,
            session: session,
            deliveryMode: deliveryMode,
            feedback: feedback,
            readHooks: readHooks
        )
        self.activity = activity
        let stateTask = Task {
            for await observation in await events.observeSession(sessionID) {
                await activity.sessionChanged(observation)
            }
        }
        self.stateTask = stateTask
        outputTask = Task {
            defer { stateTask.cancel() }
            let result = await Self.readOutput(
                wire: wire,
                activity: activity,
                buffer: buffer,
                negotiator: negotiator,
                deliveryMode: deliveryMode,
                readHooks: readHooks
            )
            buffer.finish()
            wire.close()
            return try result.get()
        }
    }

    deinit {
        wire.close()
        outputTask.cancel()
        stateTask.cancel()
        buffer.abort()
        feedback.finish()
        let activity = self.activity
        Task {
            await activity.release()
        }
    }

    static func start(
        on wire: AirTTYHTTPResponse, negotiator: AirTTYControlNegotiator
    ) async throws -> (AirTTYPTYSessionControlMessage, AirTTYRoute) {
        let first = try await readControl(on: wire, negotiator: negotiator)
        guard case .session(let session) = first else {
            throw AirTTYConnectionHTTP.protocolError("PTY stream did not start with session metadata")
        }
        let second = try await readControl(on: wire, negotiator: negotiator)
        guard case .route(let route) = second else {
            throw AirTTYConnectionHTTP.protocolError("PTY session metadata was not followed by a route")
        }
        return (session, route.route)
    }

    private static func readControl(
        on wire: AirTTYHTTPResponse, negotiator: AirTTYControlNegotiator
    ) async throws -> AirTTYPTYControlMessage {
        let frame = try await AirTTYStreamFrame.read(on: wire)
        guard frame.type == AirTTYPTYFrame.control else {
            throw AirTTYConnectionHTTP.protocolError("Expected PTY control frame")
        }
        try frame.validateControlPayloadBudget()
        let control = try frame.decode(AirTTYPTYControlMessage.self)
        if case .error(let terminal) = control { throw terminal.error }
        // A different request might have observed a daemon restart during the read.
        try await control.validate(capabilities: negotiator.capabilities(for: wire))
        return control
    }

    private static func readOutput(
        wire: AirTTYHTTPResponse,
        activity: AirTTYPTYActivity,
        buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>,
        negotiator: AirTTYControlNegotiator,
        deliveryMode: AirTTYPTYDeliveryMode,
        readHooks: AirTTYPTYReadHooks?
    ) async -> Result<Int32?, any Error> {
        var readStartCount = 0
        var readCompleteCount = 0
        do {
            while let reservation = await buffer.reserveCapacity(), !Task.isCancelled {
                readStartCount += 1
                readHooks?.onReadStart?(readStartCount)
                let frame: AirTTYStreamFrame
                do {
                    frame = try await AirTTYStreamFrame.read(on: wire)
                } catch {
                    reservation.cancel()
                    throw error
                }
                readCompleteCount += 1
                readHooks?.onReadComplete?(readCompleteCount)
                switch frame.type {
                case AirTTYPTYFrame.data:
                    let events: [AirTTYTerminalEvent]
                    let items: [(element: AirTTYTerminalEvent, byteCost: Int)]
                    do {
                        events = try await activity.handleData(frame.payload)
                        items = try events.map { ($0, try $0.validatedBufferedByteCost()) }
                    } catch {
                        reservation.cancel()
                        throw error
                    }
                    if items.isEmpty {
                        reservation.cancel()
                    } else {
                        guard try await buffer.commitFrame(reservation, items: items) else {
                            await activity.streamEnded()
                            return .success(nil)
                        }
                        if deliveryMode == .directP1 {
                            for event in events {
                                if case .shellReplaced(let generation) = event {
                                    try await activity.acknowledgeShellGeneration(generation)
                                }
                            }
                        }
                    }
                case AirTTYPTYFrame.exit:
                    reservation.cancel()
                    let exit = try frame.decode(Exit.self)
                    await activity.acceptHostExit()
                    return .success(exit.exitCode)
                case AirTTYPTYFrame.ping:
                    reservation.cancel()
                    try await activity.sendControl(AirTTYPTYFrame.pong)
                case AirTTYPTYFrame.pong:
                    reservation.cancel()
                    continue
                case AirTTYPTYFrame.control:
                    let message: AirTTYPTYControlMessage
                    let events: [AirTTYTerminalEvent]
                    let items: [(element: AirTTYTerminalEvent, byteCost: Int)]
                    do {
                        try frame.validateControlPayloadBudget()
                        message = try frame.decode(AirTTYPTYControlMessage.self)
                        try await message.validate(capabilities: negotiator.capabilities(for: wire))
                        events = try await activity.handleControl(message)
                        items = try events.map { ($0, try $0.validatedBufferedByteCost()) }
                    } catch {
                        reservation.cancel()
                        throw error
                    }
                    if items.isEmpty {
                        reservation.cancel()
                    } else {
                        guard try await buffer.commitFrame(reservation, items: items) else {
                            await activity.streamEnded()
                            return .success(nil)
                        }
                        if deliveryMode == .directP1 {
                            for event in events {
                                if case .shellReplaced(let generation) = event {
                                    try await activity.acknowledgeShellGeneration(generation)
                                }
                            }
                        }
                    }
                default:
                    reservation.cancel()
                    throw AirTTYConnectionHTTP.protocolError("Unknown PTY frame")
                }
            }
            await activity.streamEnded()
            return .success(nil)
        } catch {
            if Task.isCancelled || error is CancellationError { return .success(nil) }
            if await activity.stopped { return .success(nil) }
            let mapped = AirTTYConnectionHTTP.connectionError(error)
            let recorded = await activity.consumeWriteFailure()
            let failure: any Error = if let recorded, (mapped as? AirTTYConnError)?.code == .daemonUnavailable {
                recorded
            } else {
                mapped
            }
            await activity.streamEnded(failure: failure as? AirTTYConnError)
            return .failure(failure)
        }
    }

    func write(_ data: Data) async throws { _ = try await activity.write(data) }

    func writeImmediately(_ data: Data) async throws -> Bool {
        try await activity.write(data, canQueue: false)
    }

    func resize(_ size: TerminalSize) async throws {
        guard UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
            throw AirTTYConnError(code: .invalidRequest, message: "PTY dimensions must fit in 16 bits")
        }
        try await activity.sendControl(AirTTYPTYFrame.resize, AirTTYConnectionJSON.makeEncoder().encode(size))
    }

    func waitExit() async throws -> Int32? { try await outputTask.value }

    var latestControlState: AirTTYPTYControlState { get async { await activity.controlState } }

    func hasAcceptedHostCloseVerdict(for requestID: String) async -> Bool {
        await activity.hasAcceptedHostCloseVerdict(for: requestID)
    }

    func requestHostClose() async -> AirTTYHostCloseSendResult {
        let requestID: String
        switch await activity.beginHostClose() {
        case .stopped: return .stopped
        case .alreadyPending(let existing): return .alreadyPending(requestID: existing)
        case .send(let generated): requestID = generated
        }
        let payload: Data
        do { payload = try AirTTYPTYCloseTracker.encodeClosePayload(requestID: requestID) }
        catch {
            await activity.clearPendingHostCloseOnSendFailure()
            return .failed(AirTTYConnectionHTTP.protocolError("Failed to encode PTY close request"))
        }
        let result = await withTaskGroup(of: AirTTYHostCloseSendResult.self) { group in
            group.addTask { [activity] in
                do {
                    try await activity.sendControl(AirTTYPTYFrame.close, payload)
                    return .sent(requestID: requestID)
                } catch {
                    if await activity.hasAcceptedHostCloseVerdict(for: requestID) { return .sent(requestID: requestID) }
                    let mapped = AirTTYConnectionHTTP.connectionError(error)
                    let connErr = (mapped as? AirTTYConnError) ?? AirTTYConnError(
                        code: .daemonUnavailable, message: error.localizedDescription, retryable: false, stage: .channel
                    )
                    return .failed(connErr)
                }
            }
            group.addTask { [activity, wire] in
                do {
                    try await Task.sleep(for: Self.closeWriteDeadline)
                    if await activity.hasAcceptedHostCloseVerdict(for: requestID) { return .sent(requestID: requestID) }
                    let timeout = AirTTYConnError(
                        code: .timedOut, message: "Timed out sending PTY close request", retryable: false, stage: .channel
                    )
                    await activity.noteTransportWriteFailure(timeout)
                    wire.close()
                    return .failed(timeout)
                } catch {
                    return .failed(AirTTYConnError(code: .cancelled, message: "Close send cancelled", retryable: false, stage: .channel))
                }
            }
            let first = await group.next() ?? .failed(AirTTYConnError(code: .internal, message: "Close send interrupted", retryable: false, stage: .channel))
            group.cancelAll()
            return first
        }
        if case .failed = result {
            if await activity.hasAcceptedHostCloseVerdict(for: requestID) { return .sent(requestID: requestID) }
            await activity.clearPendingHostCloseOnSendFailure()
            wire.close()
        }
        return result
    }

    func noteTransportWriteFailure(_ error: AirTTYConnError) async { await activity.noteTransportWriteFailure(error) }

    /// Stops new socket reads, new inputs, handoff flushing, and ACKs without clearing accepted
    /// L1 events or blocking on the consumer (Clause 8).
    func stopReadingForDrain() async {
        _ = await activity.beginStop(preservePending: false)
        // Cancel only the producer. commitFrame keeps its admitted prefix and
        // releases the remaining reservation even when L1 has no consumer yet.
        outputTask.cancel()
        buffer.stopProducing()
        wire.close()
        stateTask.cancel()
    }

    func waitDrainCleanup() async { _ = await outputTask.result }

    func abortTransport() async {
        _ = await activity.beginStop(preservePending: false)
        wire.close()
        stateTask.cancel()
        buffer.abort()
        _ = await outputTask.result
    }

    func releaseAdoptedInput() async -> (events: [AirTTYPTYInputEvent], error: (any Error)?) {
        await activity.releaseHandoffForAttachment()
    }

    func cancelAdoptedInput() async { await activity.cancelAdoptedInput() }

    func notifyHandoffDelivered(clientInstanceID: String) {
        activity.deliveryGate.markHandoffDelivered(clientInstanceID: clientInstanceID)
    }

    func notifyShellReplacedDelivered(clientInstanceID: String, generation: UInt64) {
        guard activity.deliveryGate.enqueueShellReplacedAck(
            clientInstanceID: clientInstanceID, generation: generation
        ) else { return }
        let activity = self.activity
        Task {
            while let nextGeneration = activity.deliveryGate.nextPendingAckGeneration() {
                do {
                    try await activity.acknowledgeShellGeneration(nextGeneration)
                } catch {
                    activity.deliveryGate.finishAckPumpOnError()
                    return
                }
            }
        }
    }

    func detach() async -> UInt64 {
        await end(AirTTYPTYFrame.detach, preservePending: ptySessionID != nil)
        return await activity.offset
    }

    func detachForTermination() async { await end(AirTTYPTYFrame.detach) }
    func close() async { await end(AirTTYPTYFrame.close) }

    private func end(_ frame: UInt8, preservePending: Bool = false) async {
        let isDetach = frame == AirTTYPTYFrame.detach
        if await activity.beginStop(preservePending: preservePending) {
            let encoded = isDetach ? AirTTYStreamFrame.encode(frame) : AirTTYPTYCloseTracker.encodeCloseFrame()
            // Bound shutdown when the peer stops reading and a write blocks ahead of the close frame.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [wire] in
                    do { try await wire.write(encoded) } catch {}
                }
                group.addTask { [wire] in
                    do {
                        try await Task.sleep(for: Self.closeWriteDeadline)
                        wire.close()
                    } catch {}
                }
                await group.next()
                group.cancelAll()
            }
        }
        wire.close()
        stateTask.cancel()
        if isDetach {
            // Unblock any full-L1 wait/enqueue without discarding already-buffered L1 events.
            buffer.finish()
        } else {
            // Active close discards unconsumed L1 events and unblocks all waiters immediately.
            buffer.abort()
        }
        _ = await outputTask.result
    }
}
