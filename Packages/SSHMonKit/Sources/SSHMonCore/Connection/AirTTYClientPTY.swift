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

final class AirTTYClientPTY: PTYHandle, Sendable {
    private struct Exit: Decodable { let exitCode: Int32 }
    private static let closeWriteDeadline: Duration = .milliseconds(250)

    let sessionID: String
    let clientInstanceID = UUID().uuidString
    let ptySessionID: String?
    let resumed: Bool
    let route: AirTTYRoute
    let output: AsyncStream<Data>
    let inputEvents: AsyncStream<AirTTYPTYInputEvent>
    private let wire: AirTTYHTTPResponse
    private let buffer: AirTTYStreamBuffer<Data>
    let activity: AirTTYPTYActivity
    private let outputTask: Task<Int32?, any Error>
    private let stateTask: Task<Void, Never>

    init(
        wire: AirTTYHTTPResponse,
        ticket: AirTTYTicketResponse,
        session: AirTTYPTYSessionControlMessage,
        route: AirTTYRoute,
        resume: AirTTYPTYResume?,
        events: ConnectionEventStore
    ) {
        self.wire = wire
        let sessionID = ticket.sessionID
        self.sessionID = sessionID
        ptySessionID = session.ptySessionId
        resumed = session.resumed
        self.route = route
        let buffer = AirTTYStreamBuffer<Data>(capacity: AirTTYConnectionWireConstants.ptyOutputBufferChunks)
        self.buffer = buffer
        output = buffer.stream()
        let (inputEvents, notices) = AsyncStream<AirTTYPTYInputEvent>.makeStream()
        self.inputEvents = inputEvents
        let offset = session.resumed && session.ptySessionId == resume?.ptySessionID ? resume?.resumeOffset ?? 0 : 0
        let activity = AirTTYPTYActivity(
            wire: wire, sessionID: sessionID, events: events, canResume: session.ptySessionId != nil,
            offset: offset, notices: notices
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
            let result = await Self.readOutput(wire: wire, activity: activity, buffer: buffer)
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

    static func start(on wire: AirTTYHTTPResponse) async throws -> (AirTTYPTYSessionControlMessage, AirTTYRoute) {
        let first = try await readControl(on: wire)
        guard case .session(let session) = first else {
            throw AirTTYConnectionHTTP.protocolError("PTY stream did not start with session metadata")
        }
        let second = try await readControl(on: wire)
        guard case .route(let route) = second else {
            throw AirTTYConnectionHTTP.protocolError("PTY session metadata was not followed by a route")
        }
        return (session, route.route)
    }

    private static func readControl(on wire: AirTTYHTTPResponse) async throws -> AirTTYPTYControlMessage {
        let frame = try await AirTTYStreamFrame.read(on: wire)
        guard frame.type == AirTTYPTYFrame.control else {
            throw AirTTYConnectionHTTP.protocolError("Expected PTY control frame")
        }
        let control = try frame.decode(AirTTYPTYControlMessage.self)
        if case .error(let terminal) = control { throw terminal.error }
        return control
    }

    private static func readOutput(
        wire: AirTTYHTTPResponse,
        activity: AirTTYPTYActivity,
        buffer: AirTTYStreamBuffer<Data>
    ) async -> Result<Int32?, any Error> {
        do {
            while await buffer.waitForCapacity(), !Task.isCancelled {
                let frame = try await AirTTYStreamFrame.read(on: wire)
                switch frame.type {
                case AirTTYPTYFrame.data:
                    if try await activity.count(frame.payload.count) {
                        await buffer.append(frame.payload)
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
                    try await activity.control(frame.decode(AirTTYPTYControlMessage.self))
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
            switch error {
            case AirTTYHTTPError.unexpectedEOF, is AirTTYSocketError:
                await activity.streamEnded(failure: failure as? AirTTYConnError, transportInterrupted: true)
            default:
                await activity.streamEnded(failure: failure as? AirTTYConnError)
            }
            return .failure(failure)
        }
    }

    var queuedInputBytes: Int { get async { await activity.queuedInputBytes } }
    var wasTransportInterrupted: Bool { get async { await activity.wasTransportInterrupted } }

    func write(_ data: Data) async throws { try await activity.write(data) }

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

    func replay(_ data: Data) async throws {
        try await activity.replay(data)
    }
}

actor AirTTYPTYAttachments {
    private struct Attachment {
        weak var handle: AirTTYClientPTY?
        let activity: AirTTYPTYActivity
    }

    private var bySession: [String: Attachment] = [:]

    func prepareResume(_ id: String) async {
        if let attachment = bySession[id], await attachment.activity.hasPendingInput() {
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
        guard let previous, await previous.activity.hasPendingInput() else { return }
        _ = await previous.handle?.detach()
        let same = handle.resumed && handle.ptySessionID == requestedID
        let pending = await previous.activity.relinquish(toSameSession: same)
        try await handle.replay(pending)
    }

    func sessionLost(_ id: String) async {
        if let previous = bySession.removeValue(forKey: id) {
            _ = await previous.activity.relinquish(toSameSession: false)
        }
    }
}
