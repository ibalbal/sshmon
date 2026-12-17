import Foundation
import os

final class AirTTYClientExec: ExecHandle, Sendable {
    let sessionID: String
    let route: AirTTYRoute
    let stdout: AsyncStream<Data>
    let stderr: AsyncStream<Data>
    private let wire: AirTTYHTTPResponse
    private let command: Task<Int32, any Error>

    init(wire: AirTTYHTTPResponse, sessionID: String, route: AirTTYRoute) {
        self.wire = wire
        self.sessionID = sessionID
        self.route = route
        // Go caps combined stdout and stderr. Independent buffers let callers drain either first.
        let (stdout, out) = AsyncStream<Data>.makeStream()
        let (stderr, err) = AsyncStream<Data>.makeStream()
        self.stdout = stdout
        self.stderr = stderr
        command = Task {
            defer {
                out.finish()
                err.finish()
                wire.close()
            }
            do {
                return try await Self.read(wire: wire, stdout: out, stderr: err)
            } catch {
                try Task.checkCancellation()
                throw AirTTYConnectionHTTP.connectionError(error)
            }
        }
    }

    deinit {
        command.cancel()
        wire.close()
    }

    func waitExit() async throws -> Int32 { try await command.value }

    func close() async {
        command.cancel()
        wire.close()
    }

    static func start(on wire: AirTTYHTTPResponse) async throws -> AirTTYRoute {
        let frame = try await AirTTYStreamFrame.read(on: wire)
        switch frame.type {
        case AirTTYConnectionWireConstants.execFrameRoute:
            return try frame.decode(AirTTYRoute.self)
        case AirTTYConnectionWireConstants.execFrameExit:
            let exit = try frame.decode(AirTTYExecExitPayload.self)
            if let failure = exit.error { throw failure }
            throw AirTTYConnectionHTTP.protocolError("Exec ended before its initial route")
        default:
            throw AirTTYConnectionHTTP.protocolError("Exec stream did not start with a route")
        }
    }

    private static func read(
        wire: AirTTYHTTPResponse,
        stdout: AsyncStream<Data>.Continuation,
        stderr: AsyncStream<Data>.Continuation
    ) async throws -> Int32 {
        while !Task.isCancelled {
            let frame = try await AirTTYStreamFrame.read(on: wire)
            switch frame.type {
            case AirTTYConnectionWireConstants.execFrameStdout:
                stdout.yield(frame.payload)
            case AirTTYConnectionWireConstants.execFrameStderr:
                stderr.yield(frame.payload)
            case AirTTYConnectionWireConstants.execFrameRoute:
                _ = try frame.decode(AirTTYRoute.self)
            case AirTTYConnectionWireConstants.execFrameExit:
                let exit = try frame.decode(AirTTYExecExitPayload.self)
                if let failure = exit.error { throw failure }
                guard let exitCode = exit.exitCode, let code = Int32(exactly: exitCode) else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid exec exit code")
                }
                return code
            default:
                throw AirTTYConnectionHTTP.protocolError("Unknown exec frame")
            }
        }
        throw CancellationError()
    }
}

final class AirTTYClientMonitor: MonitorHandle, Sendable {
    private struct Kind: Decodable { let kind: String? }

    private enum Line {
        case route(AirTTYRoute)
        case metrics(String)
    }

    private final class Input: Sendable {
        private let channel: OSAllocatedUnfairLock<AirTTYHTTPResponse?>

        private let onClose: @Sendable () -> Void

        init(_ wire: AirTTYHTTPResponse, onClose: @escaping @Sendable () -> Void) {
            self.onClose = onClose
            channel = OSAllocatedUnfairLock(initialState: wire)
        }

        private var wire: AirTTYHTTPResponse? { channel.withLock { $0 } }

        func nextLine() async throws -> String? {
            guard let active = wire else { return nil }
            do {
                while true {
                    try Task.checkCancellation()
                    let line = try await AirTTYClientMonitor.read(on: active)
                    guard wire != nil else { return nil }
                    switch line {
                    case .metrics(let text): return text
                    case .route: continue
                    }
                }
            } catch {
                // An explicit close interrupts the socket read and ends the stream normally.
                guard close() else { return nil }
                throw AirTTYConnectionHTTP.connectionError(error)
            }
        }

        func setDetailActive(_ active: Bool) async throws {
            do {
                guard let wire else { throw AirTTYSocketError.unavailable }
                try await wire.write(Data((active ? "detail\n" : "basic\n").utf8))
            } catch {
                throw AirTTYConnectionHTTP.connectionError(error)
            }
        }

        @discardableResult
        func close() -> Bool {
            let wire = channel.withLock { wire in
                defer { wire = nil }
                return wire
            }
            if wire != nil { onClose() }
            wire?.close()
            return wire != nil
        }
    }

    let sessionID: String
    let route: AirTTYRoute
    let lines: AsyncThrowingStream<String, any Error>
    private let input: Input

    init(wire: AirTTYHTTPResponse, sessionID: String, route: AirTTYRoute,
         onClose: @escaping @Sendable () -> Void = {}) {
        self.sessionID = sessionID
        self.route = route
        let input = Input(wire, onClose: onClose)
        self.input = input
        lines = AsyncThrowingStream(unfolding: { try await input.nextLine() })
    }

    deinit { input.close() }

    static func start(on wire: AirTTYHTTPResponse) async throws -> AirTTYRoute {
        guard case .route(let route) = try await read(on: wire) else {
            throw AirTTYConnectionHTTP.protocolError("Monitor stream did not start with a route")
        }
        return route
    }

    private static func read(on wire: AirTTYHTTPResponse) async throws -> Line {
        guard let data = try await wire.readTerminatedLine(maxBytes: 2 * 1024 * 1024) else {
            throw AirTTYHTTPError.unexpectedEOF
        }
        let prefix = AirTTYConnectionWireConstants.monitorLinePrefix
        guard let line = String(data: data, encoding: .utf8), line.hasPrefix(prefix) else {
            throw AirTTYConnectionHTTP.protocolError("Invalid monitor line")
        }
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let payload = Data(data.dropFirst(prefix.utf8.count))
        switch try decoder.decode(Kind.self, from: payload).kind {
        case AirTTYConnectionWireConstants.monitorKindRoute:
            return .route(try decoder.decode(AirTTYMonitorRouteMessage.self, from: payload).route)
        case AirTTYConnectionWireConstants.monitorKindError:
            throw try decoder.decode(AirTTYMonitorFailure.self, from: payload).error
        default:
            return .metrics(line)
        }
    }

    func setDetailActive(_ active: Bool) async throws { try await input.setDetailActive(active) }

    func close() async { input.close() }
}
