import Foundation
import os

/// One outstanding request on one installed handle. Invalidation is synchronous
/// even when the wire writer is suspended behind another frame.
final class AirTTYControlClaim: Sendable {
    let sessionID: String
    let instanceID: String
    let generation: UInt64
    let permit: AirTTYTerminalStartPermit
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(handle: any AirTTYPTYHandshake, generation: UInt64, permit: AirTTYTerminalStartPermit) {
        sessionID = handle.sessionID
        instanceID = handle.clientInstanceID
        self.generation = generation
        self.permit = permit
    }

    func invalidate() { active.withLock { $0 = false } }

    func matches(_ sessionID: String, _ instanceID: String, _ generation: UInt64) -> Bool {
        self.sessionID == sessionID && self.instanceID == instanceID && self.generation == generation
            && permit.whileLive() && active.withLock { $0 }
    }

    func payload(_ size: TerminalSize) throws -> Data {
        struct Frame: Encodable {
            let type = AirTTYPTYControlType.claimControl
            let cols: Int
            let rows: Int
        }
        guard size.cols > 0, size.rows > 0, UInt16(exactly: size.cols) != nil, UInt16(exactly: size.rows) != nil else {
            throw AirTTYConnError(code: .invalidRequest, message: "Invalid PTY dimensions")
        }
        return try AirTTYConnectionJSON.makeEncoder().encode(Frame(cols: size.cols, rows: size.rows))
    }
}

extension AirTTYTerminalAttachment {
    public func write(_ data: Data, token: TerminalWriteToken) async {
        _ = try? await submit(data, sessionID: nil, token: token)
    }

    public func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
        try await submit(data, sessionID: sessionID, token: token)
    }

    private func submit(_ data: Data, sessionID: String?, token: TerminalWriteToken) async throws -> Bool {
        guard !data.isEmpty, !isDrainingOrTerminal else { return false }
        guard lifecycle?.whileLive() == true, let target = handle as? any AirTTYPTYHandshake,
              token.handleID == target.clientInstanceID, let generation = token.generation,
              sessionID == nil || sessionID == target.sessionID, token.isCurrent() else {
            _ = try? await buffer.enqueue(.input(.discarded(bytes: data.count)))
            return false
        }
        if sessionID != nil {
            guard case .attached = phase else { return false }
        }
        do {
            return try await target.write(data, canQueue: sessionID == nil, forGeneration: generation)
        } catch {
            await propagateWriteFailure(error, on: target)
            throw error
        }
    }

    func invalidateClaim() {
        pendingClaim?.request.invalidate()
        pendingClaim = nil
    }

    public func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, size: TerminalSize) async throws -> Bool {
        guard case .attached = phase, pendingClose == nil, let lifecycle, lifecycle.whileLive(),
              let target = handle as? any AirTTYPTYHandshake, target.sessionID == sessionID else { return false }
        if let pendingClaim {
            if pendingClaim.request.generation == expectedGeneration { return try await pendingClaim.task.value }
            guard expectedGeneration > pendingClaim.request.generation else { return false }
            invalidateClaim()
        }
        let claim = AirTTYControlClaim(handle: target, generation: expectedGeneration, permit: lifecycle)
        let task = Task { try await target.claimControl(claim, size: size) }
        pendingClaim = (claim, task)
        defer { if pendingClaim?.request === claim { invalidateClaim() } }
        return try await task.value
    }
}

extension AirTTYPTYActivity {
    static func writeDeniedReason(for control: AirTTYPTYControlState) -> String {
        control.controllerDeviceName != nil
            ? "session write control is held by another attachment"
            : "attachment is in observer mode; send claim_control to write"
    }

    static func permissionDeniedError(_ reason: String) -> AirTTYConnError {
        AirTTYConnError(code: .policyDenied, message: reason, retryable: false, stage: .channel, reason: .notPermitted)
    }
}
