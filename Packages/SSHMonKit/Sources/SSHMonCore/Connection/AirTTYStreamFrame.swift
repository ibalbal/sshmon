import Foundation

struct AirTTYStreamFrame: Sendable {
    static let maxBytes = 1024 * 1024

    let type: UInt8
    let payload: Data

    static func read(on wire: AirTTYHTTPResponse) async throws -> Self {
        let header = try await wire.readExactly(5)
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard length <= maxBytes else {
            throw AirTTYConnectionHTTP.protocolError("Stream frame exceeds 1 MiB")
        }
        return Self(type: header[header.startIndex], payload: try await wire.readExactly(length))
    }

    static func encode(_ type: UInt8, _ bytes: Data = Data()) -> Data {
        precondition(bytes.count <= maxBytes)
        var length = UInt32(bytes.count).bigEndian
        var data = Data([type])
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }

    func decode<Value: Decodable>(_ type: Value.Type) throws -> Value {
        try AirTTYConnectionJSON.makeDecoder().decode(type, from: payload)
    }

    func validateControlPayloadBudget() throws {
        guard payload.count <= AirTTYStreamBudget.maxSingleEventBytes else {
            throw AirTTYConnectionHTTP.protocolError(
                "PTY control frame payload (\(payload.count) bytes) exceeds \(AirTTYStreamBudget.maxSingleEventBytes)-byte budget"
            )
        }
    }
}

enum AirTTYStreamBudget {
    static let l1MaxEvents = AirTTYConnectionWireConstants.ptyOutputBufferChunks
    static let l1MaxBytes = 1024 * 1024
    static let l2MaxEvents = 16
    static let l2MaxBytes = 256 * 1024
    static let maxOutputSegmentBytes = 64 * 1024
    static let maxSingleEventBytes = l2MaxBytes
}

struct AirTTYStreamBufferMetrics: Sendable, Equatable {
    let bufferedEvents: Int
    let bufferedBytes: Int
    /// Unbuffered bytes already read/pulled and awaiting buffered admission (`inFlightBytes = bufferedBytes + reservedBytes`).
    let reservedBytes: Int
    /// Number of currently active uncommitted capacity reservation tokens.
    let activeReservations: Int
    var inFlightBytes: Int { bufferedBytes + reservedBytes }
    let peakBufferedEvents: Int
    let peakBufferedBytes: Int
    let peakInFlightBytes: Int
    let enqueueCount: Int
    let dequeueCount: Int
    let capacityWaitCount: Int
    let waitingProducers: Int
}

struct AirTTYStreamBufferHooks: Sendable {
    var onReserve: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?
    var onCapacityWaitEnter: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?
    var onCapacityWaitExit: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?
    var onEnqueue: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?
    var onDequeue: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?
    var onAbort: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?

    init(
        onReserve: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil,
        onCapacityWaitEnter: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil,
        onCapacityWaitExit: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil,
        onEnqueue: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil,
        onDequeue: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil,
        onAbort: (@Sendable (AirTTYStreamBufferMetrics) -> Void)? = nil
    ) {
        self.onReserve = onReserve
        self.onCapacityWaitEnter = onCapacityWaitEnter
        self.onCapacityWaitExit = onCapacityWaitExit
        self.onEnqueue = onEnqueue
        self.onDequeue = onDequeue
        self.onAbort = onAbort
    }
}

protocol AirTTYControlEventCostEncoder: Sendable {
    func encode<Value: Encodable>(_ value: Value) throws -> Data
}

struct AirTTYDefaultControlEventCostEncoder: AirTTYControlEventCostEncoder {
    func encode<Value: Encodable>(_ value: Value) throws -> Data {
        try AirTTYConnectionJSON.makeEncoder().encode(value)
    }
}

extension AirTTYTerminalEvent {
    /// Strict encoded byte cost for L1/L2 budgeting (§1 Rule 3, §2 Clause 7).
    /// Output segments bill exact payload bytes (≤ `maxSingleEventBytes`); control events bill
    /// actual encoded JSON byte length. Never clamps and never falls back to 1 byte on failure:
    /// exceeding `maxSingleEventBytes` or encoding failure throws a non-retryable protocol error.
    func validatedBufferedByteCost(
        using encoder: any AirTTYControlEventCostEncoder = AirTTYDefaultControlEventCostEncoder()
    ) throws -> Int {
        let bytes = try rawEncodedByteCost(using: encoder)
        guard bytes >= 0, bytes <= AirTTYStreamBudget.maxSingleEventBytes else {
            throw AirTTYConnectionHTTP.protocolError(
                "PTY stream event encoded size (\(bytes) bytes) exceeds \(AirTTYStreamBudget.maxSingleEventBytes)-byte budget"
            )
        }
        return bytes
    }

    #if DEBUG
    /// Unclamped byte cost for `FakePTYHandle` (`#if DEBUG` test double only); production callers use
    /// `validatedBufferedByteCost()`. Never clamps and never falls back to 1 byte on encoding failure.
    var bufferedByteCost: Int {
        (try? rawEncodedByteCost(using: AirTTYDefaultControlEventCostEncoder()))
            ?? (AirTTYStreamBudget.maxSingleEventBytes + 1)
    }
    #endif

    private func rawEncodedByteCost(using encoder: any AirTTYControlEventCostEncoder) throws -> Int {
        switch self {
        case .output(let output):
            guard output.bytes.count >= 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid negative PTY output byte count")
            }
            return output.bytes.count
        case .attached(let info):
            return try Self.encodedJSONByteCount(AttachedCostPayload(info: info), using: encoder)
        case .streamGap(let resumeAt):
            return try Self.encodedJSONByteCount(StreamGapCostPayload(baseOffset: resumeAt), using: encoder)
        case .replayEnded(let at):
            return try Self.encodedJSONByteCount(ReplayEndedCostPayload(at: at), using: encoder)
        case .replayLegChanged(let leg, let inReplay):
            return try Self.encodedJSONByteCount(ReplayLegChangedCostPayload(leg: leg, inReplay: inReplay), using: encoder)
        case .outputSize(let cols, let rows, let atOffset):
            return try Self.encodedJSONByteCount(
                AirTTYPTYOutputSizeControlMessage(cols: cols, rows: rows, atOffset: atOffset), using: encoder
            )
        case .shellReplaced(let generation):
            return try Self.encodedJSONByteCount(ShellReplacedCostPayload(shellGeneration: generation), using: encoder)
        case .routeChanged(let route):
            return try Self.encodedJSONByteCount(AirTTYPTYRouteControlMessage(route: route), using: encoder)
        case .controlChanged(let state):
            return try Self.encodedJSONByteCount(ControlChangedCostPayload(state: state), using: encoder)
        case .controlDenied(let reason, let kind):
            return try Self.encodedJSONByteCount(ControlDeniedCostPayload(reason: reason, kind: kind), using: encoder)
        case .reconnecting(let attempt, let retryInSeconds):
            return try Self.encodedJSONByteCount(
                ReconnectingCostPayload(attempt: attempt, retryInSeconds: retryInSeconds), using: encoder
            )
        case .reconnected:
            return try Self.encodedJSONByteCount(ReconnectedCostPayload(), using: encoder)
        case .input(let inputEvent):
            return try Self.encodedJSONByteCount(InputCostPayload(event: inputEvent), using: encoder)
        case .daemonRestarting:
            return try Self.encodedJSONByteCount(DaemonRestartingCostPayload(), using: encoder)
        case .reconnectFailed(let error):
            return try Self.encodedJSONByteCount(AirTTYPTYErrorControlMessage(error: error), using: encoder)
        case .ended(let exitCode, let error):
            if let error {
                return try Self.encodedJSONByteCount(AirTTYPTYErrorControlMessage(error: error), using: encoder)
            }
            if let exitCode {
                return try Self.encodedJSONByteCount(EndedExitCodeCostPayload(exitCode: exitCode), using: encoder)
            }
            return try Self.encodedJSONByteCount(EndedCostPayload(), using: encoder)
        }
    }

    private static func encodedJSONByteCount<Value: Encodable>(
        _ value: Value,
        using encoder: any AirTTYControlEventCostEncoder
    ) throws -> Int {
        let encoded: Data
        do {
            encoded = try encoder.encode(value)
        } catch let error as AirTTYConnError {
            throw error
        } catch {
            throw AirTTYConnectionHTTP.protocolError(
                "Failed to encode PTY control event for budget accounting: \(error.localizedDescription)"
            )
        }
        guard !encoded.isEmpty else {
            throw AirTTYConnectionHTTP.protocolError("Encoded PTY control event payload was empty")
        }
        return encoded.count
    }
}

private struct AttachedCostPayload: Encodable {
    let type = "session"
    let sessionId: String
    let ptySessionId: String?
    let resumed: Bool
    let replayFrom: UInt64
    let replayUntil: UInt64
    let shellGeneration: UInt64
    let replacedSession: Bool
    let accessScope: AirTTYAttachAccessScope?
    let route: AirTTYRoute

    init(info: AirTTYTerminalAttachedInfo) {
        sessionId = info.sessionID
        ptySessionId = info.ptySessionID
        resumed = info.resumed
        replayFrom = info.replayFrom
        replayUntil = info.replayUntil
        shellGeneration = info.shellGeneration
        replacedSession = info.replacedSession
        accessScope = info.accessScope
        route = info.route
    }
}

private struct StreamGapCostPayload: Encodable {
    let type = "overflow_reset"
    let baseOffset: UInt64
}

private struct ReplayEndedCostPayload: Encodable {
    let type = "replayEnded"
    let at: UInt64
}

private struct ReplayLegChangedCostPayload: Encodable {
    let type = "replayLegChanged"
    let leg: UInt64
    let inReplay: Bool
}

private struct ShellReplacedCostPayload: Encodable {
    let type = "shellReplaced"
    let shellGeneration: UInt64
}

private struct ControlChangedCostPayload: Encodable {
    let type = "presence_update"
    let yourRole: AirTTYPTYControlState.Role
    let writeMode: String
    let controllerDeviceName: String?
    let controlLease: String?

    init(state: AirTTYPTYControlState) {
        yourRole = state.role
        writeMode = state.writeMode
        controllerDeviceName = state.controllerDeviceName
        controlLease = state.controlLease
    }
}

private struct ControlDeniedCostPayload: Encodable {
    let type: String
    let reason: String

    init(reason: String, kind: AirTTYControlDeniedKind) {
        self.type = kind == .close ? "closeDenied" : "control_denied"
        self.reason = reason
    }
}

private struct ReconnectingCostPayload: Encodable {
    let state = "reconnecting"
    let attempt: Int
    let retryInSeconds: Double?
}

private struct ReconnectedCostPayload: Encodable {
    let state = "connected"
}

private struct InputCostPayload: Encodable {
    let type: String
    let bytes: Int

    init(event: AirTTYPTYInputEvent) {
        switch event {
        case .queued(let totalBytes):
            type = "inputQueued"; bytes = totalBytes
        case .flushed(let count):
            type = "inputFlushed"; bytes = count
        case .discarded(let count):
            type = "inputDropped"; bytes = count
        case .queueFull(let rejectedBytes):
            type = "inputQueueFull"; bytes = rejectedBytes
        }
    }
}

private struct DaemonRestartingCostPayload: Encodable {
    let type = "daemonRestarting"
}

private struct EndedExitCodeCostPayload: Encodable {
    let exitCode: Int32
}

private struct EndedCostPayload: Encodable {
    let type = "ended"
}
