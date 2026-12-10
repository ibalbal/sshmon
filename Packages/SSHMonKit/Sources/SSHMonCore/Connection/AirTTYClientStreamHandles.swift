import Foundation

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
        // Go caps combined stdout and stderr at 4 MiB. Independent buffers let callers drain either first.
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
        if frame.type == AirTTYConnectionWireConstants.execFrameExit {
            let exit = try frame.decode(AirTTYExecExitPayload.self)
            if let failure = exit.error { throw failure }
        }
        guard frame.type == AirTTYConnectionWireConstants.execFrameRoute else {
            throw AirTTYConnectionHTTP.protocolError("Exec stream did not start with a route")
        }
        return try frame.decode(AirTTYRoute.self)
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
        case error(String, AirTTYConnError)
    }

    let sessionID: String
    let route: AirTTYRoute
    let lines: AsyncStream<String>
    private let wire: AirTTYHTTPResponse
    private let reader: Task<Void, Never>
    private let buffer: AirTTYStreamBuffer<String>

    init(wire: AirTTYHTTPResponse, sessionID: String, route: AirTTYRoute) {
        self.wire = wire
        self.sessionID = sessionID
        self.route = route
        let buffer = AirTTYStreamBuffer<String>(capacity: 16)
        self.buffer = buffer
        lines = buffer.stream()
        reader = Task {
            defer { wire.close() }
            do {
                try await Self.readLines(on: wire, buffer: buffer)
            } catch {
                if !Task.isCancelled,
                   let failure = AirTTYConnectionHTTP.connectionError(error) as? AirTTYConnError,
                   let payload = try? AirTTYConnectionJSON.makeEncoder().encode(AirTTYMonitorErrorMessage(error: failure)) {
                    let line = AirTTYConnectionWireConstants.monitorLinePrefix + String(decoding: payload, as: UTF8.self)
                    await buffer.append(line)
                }
            }
            await buffer.finish()
        }
    }

    deinit {
        reader.cancel()
        wire.close()
        let buffer = self.buffer
        Task { await buffer.finish() }
    }

    static func start(on wire: AirTTYHTTPResponse) async throws -> AirTTYRoute {
        switch try await read(on: wire) {
        case .route(let route): return route
        case .error(_, let failure): throw failure
        case .metrics:
            throw AirTTYConnectionHTTP.protocolError("Monitor stream did not start with a route")
        }
    }

    private static func readLines(on wire: AirTTYHTTPResponse, buffer: AirTTYStreamBuffer<String>) async throws {
        while await buffer.waitForCapacity(), !Task.isCancelled {
            switch try await read(on: wire) {
            case .route: continue
            case .metrics(let line):
                await buffer.append(line)
            case .error(let line, _):
                await buffer.append(line)
                return
            }
        }
    }

    private static func read(on wire: AirTTYHTTPResponse) async throws -> Line {
        guard let data = try await wire.readTerminatedLine(maxBytes: 2 * 1024 * 1024) else {
            throw AirTTYHTTPError.unexpectedEOF
        }
        let prefix = AirTTYConnectionWireConstants.monitorLinePrefix
        guard let line = String(data: data, encoding: .utf8), line.hasPrefix(prefix) else {
            throw AirTTYConnectionHTTP.protocolError("Invalid monitor line")
        }
        let decoder = AirTTYConnectionJSON.makeWireDecoder()
        let payload = Data(data.dropFirst(prefix.utf8.count))
        switch try decoder.decode(Kind.self, from: payload).kind {
        case AirTTYConnectionWireConstants.monitorKindRoute:
            return .route(try decoder.decode(AirTTYMonitorRouteMessage.self, from: payload).route)
        case AirTTYConnectionWireConstants.monitorKindError:
            return .error(line, try decoder.decode(AirTTYMonitorErrorMessage.self, from: payload).error)
        default:
            return .metrics(line)
        }
    }

    func setDetailActive(_ active: Bool) async throws {
        do { try await wire.write(Data((active ? "detail\n" : "basic\n").utf8)) }
        catch { throw AirTTYConnectionHTTP.connectionError(error) }
    }

    func close() async {
        reader.cancel()
        wire.close()
        await buffer.finish()
    }
}
