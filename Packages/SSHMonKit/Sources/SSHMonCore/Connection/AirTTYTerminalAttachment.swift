import Foundation

/// Immutable identity from the opening handshake, before any in-stream replacements.
protocol AirTTYPTYHandshake: PTYHandle {
    var shellGeneration: UInt64 { get }
    func replayStart(resume: AirTTYPTYResume?) -> UInt64
}

public struct AirTTYTerminalAttachedInfo: Sendable, Equatable {
    public let sessionID: String
    public let ptySessionID: String?
    public let route: AirTTYRoute
    public let resumed: Bool
    public let replayFrom: UInt64
    public let shellGeneration: UInt64
    public let replacedSession: Bool
}

public enum AirTTYTerminalEvent: Sendable, Equatable {
    case attached(AirTTYTerminalAttachedInfo)
    case output(Data)
    case shellReplaced
    case input(AirTTYPTYInputEvent)
    case daemonRestarting
    case reconnectFailed(AirTTYConnError)
    case ended(exitCode: Int32?, error: AirTTYConnError?)
}

/// Owns one terminal attachment for the lifetime of its event stream.
public actor AirTTYTerminalAttachment {
    private enum Shutdown {
        case close
        case detach

        func end(_ handle: any PTYHandle) async {
            if self == .detach, handle.ptySessionID != nil {
                _ = await handle.detach()
            } else {
                await handle.close()
            }
        }
    }

    private enum Phase {
        case idle
        case opening
        case attached
        case waiting(LinkEdges)
        case stopped(Shutdown)
        case finished
    }

    public nonisolated let events: AsyncStream<AirTTYTerminalEvent>
    private let publish: AsyncStream<AirTTYTerminalEvent>.Continuation
    private let service: any ConnectionService
    private let target: AirTTYTarget
    private let term: String
    private let name: String?
    private let labels: [String: String]
    private let initialResume: AirTTYPTYResume?
    private let requestContext: AirTTYConnectionRequestContext
    private var size: TerminalSize
    private var phase = Phase.idle
    private var handle: (any PTYHandle)?
    private var inputForwarder: Task<Void, Never>?
    private var task: Task<Void, Never>?

    public init(
        service: any ConnectionService,
        target: AirTTYTarget,
        size: TerminalSize,
        term: String,
        name: String? = nil,
        labels: [String: String] = [:],
        resume: AirTTYPTYResume? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) {
        self.service = service
        self.target = target
        self.size = size
        self.term = term
        self.name = name
        self.labels = labels
        self.initialResume = resume
        self.requestContext = requestContext
        (events, publish) = AsyncStream.makeStream()
    }

    public func start() {
        guard case .idle = phase else { return }
        phase = .opening
        task = Task { await run() }
    }

    public func write(_ data: Data) async {
        await write(data, to: handle)
    }

    /// Writes input derived from one attachment only while its handle is current.
    public func write(_ data: Data, forSessionID sessionID: String) async {
        guard case .attached = phase, let handle, handle.sessionID == sessionID else { return }
        await write(data, to: handle)
    }

    /// Returns whether these bytes were written to the control channel for the current
    /// terminal, without queueing input for a future connection.
    public func writeImmediately(_ data: Data, forSessionID sessionID: String) async throws -> Bool {
        guard case .attached = phase, let handle = handle as? AirTTYClientPTY,
              handle.sessionID == sessionID else { return false }
        return try await handle.writeImmediately(data)
    }

    private func write(_ data: Data, to handle: (any PTYHandle)?) async {
        // The read side delivers the terminal result, including write and resize failures.
        try? await handle?.write(data)
    }

    public func resize(_ size: TerminalSize) async {
        self.size = size
        try? await handle?.resize(size)
    }

    public func reconnectNow() async {
        if case .waiting(let edges) = phase {
            edges.requestReconnect()
            return
        }
        guard let handle else { return }
        do {
            try await service.reconnectNow(sessionID: handle.sessionID)
        } catch {
            guard !Task.isCancelled, self.handle?.clientInstanceID == handle.clientInstanceID else { return }
            publish.yield(.reconnectFailed(connectionError(error)))
        }
    }

    public func detach() async { await stop(.detach) }

    public func close() async { await stop(.close) }

    private func stop(_ shutdown: Shutdown) async {
        switch phase {
        case .stopped, .finished:
            await task?.value
        default:
            let running = task
            // End an active PTY before cancelling its output iterator so the close or
            // detach frame can reach the peer. A link wait has no live output to drain.
            switch phase {
            case .attached: break
            default: running?.cancel()
            }
            phase = .stopped(shutdown)
            let handle = self.handle
            self.handle = nil
            publish.yield(.ended(exitCode: nil, error: nil))
            publish.finish()
            if let handle { await shutdown.end(handle) }
            running?.cancel()
            // An explicit detach can leave managed input pending for a future attachment.
            inputForwarder?.cancel()
            await inputForwarder?.value
            inputForwarder = nil
            await running?.value
        }
    }

    private func run() async {
        defer { task = nil }
        var resume = initialResume
        var trigger: LinkEdges.Trigger?
        let background = AirTTYConnectionRequestContext(source: .background, owner: requestContext.owner)
        while !Task.isCancelled {
            // Subscribe before the open so an edge can be buffered before a PTY failure.
            let edges = await LinkEdges(events: service.events)
            defer { edges.cancel() }
            do {
                let attemptedResume = resume
                let context: AirTTYConnectionRequestContext = switch trigger {
                case .reconnect: .init(source: .foreground, owner: requestContext.owner)
                case .linkReady: background
                case nil: requestContext
                }
                let (opened, requestedSize) = try await open(resume: &resume, context: context)
                try await attach(opened, attemptedResume: attemptedResume)
                guard case .attached = phase else { return }
                if size != requestedSize { try? await opened.resize(size) }
                let exitCode = try await forwardOutput(from: opened)
                await finish(exitCode: exitCode, error: nil)
                return
            } catch {
                guard !Task.isCancelled else { return }
                if case .stopped = phase { return }
                let failure = connectionError(error)
                guard failure.code == .daemonUnavailable else {
                    await finish(exitCode: nil, error: failure)
                    return
                }

                // An open failure keeps the resume offset from the last detached handle.
                let interrupted: (any PTYHandle)? = if case .attached = phase { handle } else { nil }
                phase = .waiting(edges)
                publish.yield(.daemonRestarting)
                if trigger == .reconnect, interrupted == nil { publish.yield(.reconnectFailed(failure)) }
                guard let next = await edges.next(), !Task.isCancelled else { return }
                switch next {
                case .failure(let error):
                    await finish(exitCode: nil, error: error)
                    return
                case .success(let reason):
                    trigger = reason
                }
                phase = .opening
                if let interrupted {
                    if let id = interrupted.ptySessionID {
                        resume = .init(ptySessionID: id, resumeOffset: await interrupted.detach())
                    } else {
                        resume = nil
                    }
                }
            }
        }
    }

    private func attach(_ opened: any PTYHandle, attemptedResume: AirTTYPTYResume?) async throws {
        if case .stopped(let shutdown) = phase {
            await shutdown.end(opened)
            return
        }
        guard let handshake = opened as? any AirTTYPTYHandshake, handshake.shellGeneration > 0 else {
            await opened.close()
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY attachment metadata")
        }
        let previous = handle
        handle = opened
        if let previous, previous.ptySessionID == nil { await previous.close() }
        // Opening a replacement relinquishes managed input. Closing an unmanaged handle
        // also ends its input stream. Deliver those notices before reporting the new handle.
        await inputForwarder?.value
        guard case .opening = phase else { return }

        phase = .attached
        let resumedSameSession = opened.resumed && opened.ptySessionID == attemptedResume?.ptySessionID
        publish.yield(.attached(.init(
            sessionID: opened.sessionID, ptySessionID: opened.ptySessionID, route: opened.route,
            resumed: opened.resumed,
            replayFrom: handshake.replayStart(resume: attemptedResume),
            shellGeneration: handshake.shellGeneration,
            replacedSession: (previous != nil || attemptedResume != nil) && !resumedSameSession
        )))
        inputForwarder = Task { [publish] in
            for await notice in opened.inputEvents { publish.yield(.input(notice)) }
        }
    }

    private func forwardOutput(from handle: any PTYHandle) async throws -> Int32? {
        if let client = handle as? AirTTYClientPTY {
            for await event in client.terminalOutput {
                guard case .attached = phase, !Task.isCancelled else { return nil }
                publish.yield(event)
            }
        } else {
            for await bytes in handle.output {
                guard case .attached = phase, !Task.isCancelled else { return nil }
                publish.yield(.output(bytes))
            }
        }
        guard case .attached = phase, !Task.isCancelled else { return nil }
        return try await handle.waitExit()
    }

    private func open(
        resume: inout AirTTYPTYResume?, context: AirTTYConnectionRequestContext
    ) async throws -> (any PTYHandle, TerminalSize) {
        try Task.checkCancellation()
        let requestedSize = size
        do {
            let opened = try await service.openPTY(
                target, size: requestedSize, term: term, name: name, labels: labels, resume: resume, requestContext: context
            )
            return (opened, requestedSize)
        } catch let error as AirTTYConnError where error.code == .sessionNotFound && resume != nil {
            try Task.checkCancellation()
            resume = nil
            let requestedSize = size
            let opened = try await service.openPTY(
                target, size: requestedSize, term: term, name: name, labels: labels, requestContext: context
            )
            return (opened, requestedSize)
        }
    }

    private func finish(exitCode: Int32?, error: AirTTYConnError?) async {
        if case .stopped = phase { return }
        await handle?.close()
        await inputForwarder?.value
        guard !Task.isCancelled else { return }
        if case .stopped = phase { return }
        inputForwarder = nil
        handle = nil
        phase = .finished
        publish.yield(.ended(exitCode: exitCode, error: error))
        publish.finish()
    }

    private func connectionError(_ error: any Error) -> AirTTYConnError {
        (error as? AirTTYConnError) ?? AirTTYConnError(code: .internal, message: error.localizedDescription)
    }
}

private struct LinkEdges: Sendable {
    enum Trigger: Sendable {
        case linkReady
        case reconnect
    }

    typealias Outcome = Result<Trigger, AirTTYConnError>
    private let triggers: AsyncStream<Outcome>
    private let send: AsyncStream<Outcome>.Continuation
    private let observer: Task<Void, Never>

    init(events: ConnectionEventStore) async {
        let updates = await events.updates()
        let (triggers, send) = AsyncStream<Outcome>.makeStream()
        self.triggers = triggers
        self.send = send
        observer = Task {
            var previous: AirTTYDaemonLink?
            for await update in updates {
                if let error = update.protocolError {
                    send.yield(.failure(error))
                    send.finish()
                    return
                }
                if previous == .down, case .up = update.link { send.yield(.success(.linkReady)) }
                previous = update.link
            }
        }
    }

    func next() async -> Outcome? {
        for await trigger in triggers { return trigger }
        return nil
    }

    func requestReconnect() { send.yield(.success(.reconnect)) }

    func cancel() {
        send.finish()
        observer.cancel()
    }
}
