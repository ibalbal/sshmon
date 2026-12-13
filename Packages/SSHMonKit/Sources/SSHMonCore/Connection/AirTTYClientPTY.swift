import Foundation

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
    private static let closeWriteDeadline: Duration = .milliseconds(250)

    let sessionID: String
    let clientInstanceID = UUID().uuidString
    let ptySessionID: String?
    let resumed: Bool
    let replayFrom: UInt64
    let shellGeneration: UInt64
    let route: AirTTYRoute
    // Two single-consumer views of the same bounded queue. The attachment
    // consumes the ordered view so a replacement cannot overtake old output.
    var terminalOutput: AsyncStream<AirTTYTerminalEvent> { buffer.stream() }
    let output: AsyncStream<Data>
    let inputEvents: AsyncStream<AirTTYPTYInputEvent>
    private let wire: AirTTYHTTPResponse
    private let buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>
    let activity: AirTTYPTYActivity
    private let outputTask: Task<Int32?, any Error>
    private let stateTask: Task<Void, Never>

    init(
        wire: AirTTYHTTPResponse,
        ticket: AirTTYTicketResponse,
        session: AirTTYPTYSessionControlMessage,
        route: AirTTYRoute,
        events: ConnectionEventStore,
        negotiator: AirTTYControlNegotiator
    ) {
        self.wire = wire
        let sessionID = ticket.sessionID
        self.sessionID = sessionID
        ptySessionID = session.ptySessionId
        resumed = session.resumed
        shellGeneration = session.shellGeneration
        replayFrom = session.replayFrom
        self.route = route
        let buffer = AirTTYStreamBuffer<AirTTYTerminalEvent>(capacity: AirTTYConnectionWireConstants.ptyOutputBufferChunks)
        self.buffer = buffer
        output = buffer.stream { event in
            guard case .output(let data) = event else { return nil }
            return data
        }
        let (inputEvents, notices) = AsyncStream<AirTTYPTYInputEvent>.makeStream()
        self.inputEvents = inputEvents
        let activity = AirTTYPTYActivity(
            wire: wire, sessionID: sessionID, events: events, canResume: session.ptySessionId != nil,
            offset: replayFrom, shellGeneration: shellGeneration, notices: notices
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
            let result = await Self.readOutput(wire: wire, activity: activity, buffer: buffer, negotiator: negotiator)
            await buffer.finish()
            wire.close()
            return try result.get()
        }
    }

    deinit {
        wire.close()
        outputTask.cancel()
        stateTask.cancel()
        let activity = self.activity
        let buffer = self.buffer
        Task {
            await buffer.finish()
            await activity.release()
        }
    }

    func replayStart(resume: AirTTYPTYResume?) -> UInt64 { replayFrom }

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
        negotiator: AirTTYControlNegotiator
    ) async -> Result<Int32?, any Error> {
        do {
            while await buffer.waitForCapacity(), !Task.isCancelled {
                let frame = try await AirTTYStreamFrame.read(on: wire)
                switch frame.type {
                case AirTTYPTYFrame.data:
                    if try await activity.count(frame.payload.count) {
                        await buffer.append(.output(frame.payload))
                    }
                case AirTTYPTYFrame.exit:
                    let exit = try frame.decode(Exit.self)
                    await activity.streamEnded()
                    return .success(exit.exitCode)
                case AirTTYPTYFrame.ping:
                    try await activity.sendControl(AirTTYPTYFrame.pong)
                case AirTTYPTYFrame.pong:
                    continue
                case AirTTYPTYFrame.control:
                    let message = try frame.decode(AirTTYPTYControlMessage.self)
                    try await message.validate(capabilities: negotiator.capabilities(for: wire))
                    try await activity.control(message)
                    if case .managed(let payload) = message, payload.type == .shellReplaced {
                        await buffer.append(.shellReplaced)
                    }
                default:
                    throw AirTTYConnectionHTTP.protocolError("Unknown PTY frame")
                }
            }
            await activity.streamEnded()
            return .success(nil)
        } catch {
            if Task.isCancelled || error is CancellationError { return .success(nil) }
            if await activity.stopped { return .success(nil) }
            let failure = AirTTYConnectionHTTP.connectionError(error)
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

    func detach() async -> UInt64 {
        await end(AirTTYPTYFrame.detach)
        return await activity.offset
    }

    func close() async { await end(AirTTYPTYFrame.close) }

    private func end(_ frame: UInt8) async {
        if await activity.beginStop(preservePending: frame == AirTTYPTYFrame.detach && ptySessionID != nil) {
            // Bound shutdown when the peer stops reading and a write blocks ahead of the close frame.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [wire] in try? await wire.write(AirTTYStreamFrame.encode(frame)) }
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
        await buffer.stopProducing()
        // The detached offset includes every admitted output frame. Let the reader finish
        // delivering that frame before finishing the buffer or exposing the offset.
        _ = await outputTask.result
    }
}

actor AirTTYPTYAttachments {
    private struct Attachment {
        weak var handle: AirTTYClientPTY?
        let activity: AirTTYPTYActivity
    }

    private var bySession: [String: Attachment] = [:]

    func prepareResume(_ id: String) async {
        if let attachment = bySession[id], !(await attachment.activity.stopped) {
            _ = await attachment.handle?.detach()
        }
    }

    func attach(_ handle: AirTTYClientPTY, replacing requestedID: String?) async throws {
        for (id, attachment) in bySession where attachment.handle == nil && id != requestedID {
            if !(await attachment.activity.hasPendingInput()), bySession[id]?.activity === attachment.activity {
                bySession.removeValue(forKey: id)
            }
        }
        let previous = requestedID.flatMap { bySession.removeValue(forKey: $0) }
        if let id = handle.ptySessionID {
            bySession[id] = Attachment(handle: handle, activity: handle.activity)
        }
        guard let previous else { return }
        let sameID = handle.resumed && handle.ptySessionID == requestedID
        let generation = sameID ? handle.shellGeneration : nil
        guard let pending = await previous.activity.relinquish(resuming: generation) else { return }
        do {
            // A hosted SSH session can resume while the shell is still reconnecting.
            // In that case the new activity owns the queue and its notices.
            let sent = try await handle.activity.write(pending, forGeneration: generation)
            await previous.activity.finishTransfer(sent ? .flushed(bytes: pending.count) : nil)
        } catch {
            // The socket may have written a prefix. Replaying that prefix again is unsafe.
            await previous.activity.finishTransfer(.discarded(bytes: pending.count))
            throw error
        }
    }

    func sessionLost(_ id: String) async {
        if let previous = bySession.removeValue(forKey: id) {
            _ = await previous.activity.relinquish(resuming: nil)
        }
    }
}
